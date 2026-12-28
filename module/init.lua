--[[
  Building Overlays

  Draws pictures on top of buildings, the way the game draws its own crenellations over the
  tower walkways: a picture that hides the empty walkway and goes away when troops step
  onto the building. The module brings no pictures of its own. Plugins list theirs (building,
  entrance direction, occupancy, gate state and spot) in an overlays.lua next to the PNGs; they
  are found by themselves or registered through registerOverlaySource.

  How it works
    * `renderGmOverlayBuilding` draws a building's extra sprites, then every path of it ends
      at the same instruction (`movzx eax, word [ebp + buildingType]`). A jump from there
      into this module's assembly runs once per building and frame, after the game's own
      overlays, so the pictures land over the units standing on the building.
    * The assembly walks a small table, one record per overlay, tests the building against
      it (type, anyone on its tiles, entrance direction on screen, gate state) and calls the
      game's own picture routine (the one `renderGM` uses for its 16 bit pictures) with a
      picture packed in the game's TGX format. That routine does the clipping and the
      zoomed-out drawing, so the pictures behave like the game's own.
    * The PNGs are packed twice, in RGB565 and RGB555, and the right copy is picked from the
      game's pixel format on every draw.
    * The line-up tool lives in the building panel: two shared items of the panel's item
      table (the ones smarter-buildings wraps as well; whoever comes second calls the first)
      draw a list of the selected building's overlays with arrow buttons and take the clicks
      on them. Clicks are handed to lua, which moves the picked overlay and saves.

  Every address is found by pattern scan or read out of the instruction that uses it, so the
  module runs on Stronghold Crusader.exe and Stronghold_Crusader_Extreme.exe alike.
]]

local png = require("png")
local panel = require("panel")
local strips = require("strips")
local overlayData = require("overlay_data")

local MODULE_FOLDERS = { "ucp/modules/building-overlays/" }   -- UCP maps this to the active version

local DEFAULTS = {
  editor = { enabled = false },
  drawing = { tile_by_tile = false, cover_units = false, hide_units = false, flags_on_top = false,
    back_flag_behind = false },
  mouse = { hover_only = false },
  keep_entrance = { enabled = false },
  flags = { follow_turn = false, on_edges = false },
}

-- Overlays the plugins may add in all.
local MAX_OVERLAYS = 64

-- Building ids (BuildingType); an overlays.lua may also use the plain number.
local BUILDINGS = {
  large_gatehouse = 45, small_gatehouse = 46,
  tower1 = 74, tower2 = 75, tower3 = 76, tower4 = 77, tower5 = 78,
  manor_house = 40, stone_keep = 41, stronghold = 42, keep_four = 43, keep_five = 44,
}

-- The tail every path of `renderGmOverlayBuilding` ends in, preceded by the `mov ecx, core
-- / call renderGM` that closes the last case. Unique in both executables. +0x46 compares the
-- building with the selected one: `cmp edx, [selectedBuilding]`.
local AOB_TAIL = "0F B7 85 ? ? ? ? 0F BF C0 8B 04 85 ? ? ? ? 33 C9 3B C1 89 4C 24 30 "
  .. "89 4C 24 34 89 44 24 24"
local TAIL_SIZE = 7                      -- the `movzx` the jump replaces
local TYPE_DISPLACEMENT_OPERAND = 3
local CORE_OPERAND = -9                  -- mov ecx, <texture render core>
local RENDER_GM_REL_OPERAND = -4         -- call renderGM
local RENDER_GM_BLIT_CALL = 0x53         -- inside renderGM: call <the TGX picture routine>
local TAIL_SELECTED = { 0x46, { 0x3B, 0x15 } }

local AOB_PIXEL_FORMAT = "81 3D ? ? ? 00 65 05 00 00 75 40"
local PIXEL_FORMAT_OPERAND = 2
-- The V view (the editor's and game's "lower the buildings" key): the flag renderMap reads,
-- command object +0x5548C4 - zero while the V view is on. Object from the key handler.
local AOB_V_VIEW = "6A 03 B9 ? ? ? ? E8 ? ? ? ? 89 2D ? ? ? ? E9"
local V_VIEW_OBJECT, V_VIEW_FIELD = 3, 0x5548C4
local AOB_MAP_ORIENTATION = "A1 ? ? ? ? 85 C0 53 55 56 57 8B E9 BF 08 00 00 00 74 22 "
  .. "83 F8 06 75 07 BF 18 3A 01 00 EB 16 83 F8 04 75 07 BF 28 74 02 00"
local MAP_ORIENTATION_OPERAND = 1

-- Building fields (the building struct is 0x32C bytes, same in both executables).
local BUILDING_SIZE = 0x32C
local B_SHOWN = 0x34                     -- displayOwnerFlag
local B_FRAMES = { 0x38, 0x3C, 0x40, 0x44 }   -- the game's own overlay frames; none = not built
local B_TYPE = 0xD2
local B_OCCUPIED = 0xB0                  -- 1 while troops stand on a tower (picks the tile art)
local B_VARIATION = 0x102                -- 0x50: entrance runs along x
local B_GATE_STATE = 0x2A2               -- 0 open, 1 closing, 2 closed, 3 opening
local VARIATION_X = 0x50

-- One record per overlay, read by the assembly.
local RECORD_SIZE = 0x40
local R_TYPE, R_UNITS, R_ENTRANCE, R_GATE, R_X, R_Y, R_W, R_H, R_DATA565, R_DATA555 =
  0, 4, 8, 0xC, 0x10, 0x14, 0x18, 0x1C, 0x20, 0x24
local R_OUT565, R_OUT555 = 0x28, 0x2C      -- the frame drawn round the picked overlay
local R_NAME = 0x30                        -- its name, for the panel list
-- The picture cut into strips one tile column wide (strips.lua): a table of
-- { data565, data555, x, width } per strip, their number, and where the cuts fall.

-- The game's own "are there units on this building's tiles" test: thiscall on the buildings
-- state (building array - 0x14), one argument, `ret 4`.
local AOB_UNITS_ON_BUILDING = "8B 44 24 04 69 C0 2C 03 00 00 53 55 03 C1 56 8B B0 0C 01 00 00 "
  .. "33 DB 85 F6 57 7E"
-- Its operands are what this module's own test reads: it walks the same footprint, but walks
-- every unit on a tile (unit +0x2A2 is the next one on the same tile) and leaves out the lord on
-- a keep (he always stands on it), and units walking through a gatehouse's passage.
local UNITS_TRANSLATE = { 0x2D, { 0x8D, 0x3C, 0xBD } }   -- lea edi, [edi*4 + tile rows]
local UNITS_TILES = { 0x3A, { 0x8D, 0x14, 0x55 } }       -- lea edx, [edx*2 + unit per tile]
local UNITS_OWNER = { 0x4E, { 0x0F, 0xBF, 0x80 } }       -- movsx eax, word [eax + unit owner]
local UNITS_PLAYERS = { 0x55, { 0x83, 0x3C, 0x85 } }     -- cmp [eax*4 + player ids], -1
local UNIT_SIZE, U_OWNER, U_TYPE, U_NEXT, LORD = 0x490, 0x96, 0x8E, 0x2A2, 55
-- Non-zero while a unit on a gatehouse is drawn walking through the passage rather than on the
-- roof (see smarter-gatehouses): those are hidden by the gatehouse anyway.
local U_PASSAGE = 0x402
local KEEP_FIRST, KEEP_LAST = 40, 44     -- manor house .. the largest keep: the lord lives there
local B_X, B_Y, B_SIZE, B_UID = 0xEE, 0xF0, 0xF8, 0xD8


-- The game's own tower and keep overlays: `cmp dword [reg + building +0xB0], edx / 0` before
-- each, in renderGmOverlayBuilding and renderGmOverlayBuilding2 (the 0x3000 bytes before the
-- tail): "troops on it" skips the crenellations and the roof together. In "only while the
-- mouse is on it" mode each becomes a call that, for a tower, notes the game's answer (GATED)
-- and lets the drawing go on; the picture hook (installSites) then skips the crenellations as
-- the game would and leaves the roof to the mouse. Every other building gets the game's answer.
local VANILLA_SEARCH = 0x3000
local REGISTERS = { [0] = "eax", "ecx", "edx", "ebx", nil, "ebp", "esi", "edi" }

-- Which building is under the mouse. renderMap writes a marker pixel under the mouse before it
-- draws each building and stores the building in the view's +0x1C when the marker got painted
-- over; it clears +0x1C when it starts a frame. The hook at that clear keeps the last frame's
-- answer (LAST_HOVER) and the view (VIEWPORT). The pixel under the mouse is (view +0x80 + mouse
-- x, view +0x84 + mouse y) on the map surface, which the operands below give.
local AOB_FRAME_START = "8B 0D ? ? ? ? 8B 93 80 00 00 00 89 4B 74 03 15 ? ? ? ? 8B 8B 84 00 00 00 "
  .. "03 D2 01 53 74 03 0D ? ? ? ? 8B 43 74 69 C9 B0 1F 00 00 03 C8 BA 01 00 00 00 89 4B 74 89 73 1C "
  .. "89 73 28"
local FRAME_START_MOUSE_X, FRAME_START_MOUSE_Y = 17, 34
local FRAME_START_HOOK, FRAME_START_SIZE = 57, 6
local VP_HOVER, VP_MOUSE_X, VP_MOUSE_Y = 0x1C, 0x80, 0x84

-- "Is the mouse on this building or on this overlay?" (ebx building, ecx record, edi / esi where
-- the building is drawn, [SCRATCH+16] its index) -> eax 1 / 0. The overlay's own rectangle
-- counts too, or a hidden overlay would show again as soon as the mouse is only over the part
-- of the picture that sticks out of the building, and flicker.

local UNITS = { empty = 0, occupied = 1, any = 2 }
local ENTRANCES = { any = 0, left = 1, right = 2 }
-- A bit per gate state (0 open, 1 closing, 2 closed, 3 opening).
local GATES = { any = 0xF, open = 0x1, closing = 0x2, closed = 0x4, opening = 0x8 }

---------------------------------------------------------------------------------------
-- The building panel
---------------------------------------------------------------------------------------

-- MenuItem layout (0x50 bytes) and the panel's item table: found through the gatehouse Repair
-- button (type 3 at 340, 466, 100 x 28), walking back to the end marker of the table before.
local ITEM_SIZE = 0x50
local ITEM_TYPE, ITEM_X, ITEM_Y, ITEM_ACTION, ITEM_RENDER = 0x00, 0x04, 0x08, 0x14, 0x1C
local TYPE_EVERY_FRAME, TYPE_BLOCK, TYPE_LAST = 0x00, 0x64, 0x66
-- BuildingMenu's static initializer and the next menu initializer both call Menu::Menu.
local BUILDING_MENU = {
  "68 ? ? ? ? B9 ? ? ? ? E8 81 93 F5 FF C3 68 ? ? ? ? B9 ? ? ? ? E8 71 93 F5 FF C3",
  "68 ? ? ? ? B9 ? ? ? ? E8 E1 92 F5 FF C3 68 ? ? ? ? B9 ? ? ? ? E8 D1 92 F5 FF C3",
}
local STATUS_LINE = { 25, 570 }          -- the shared work status line every building shows

-- handleMenuElementsCallbacks: the mouse and its "is the mouse in this box" test.
local AOB_MENU_ITEM = "8B 56 10 8B 46 4C 8B 4E 0C 52 8B 50 08 03 56 08 8B 40 04 03 46 04 51 52 50 "
  .. "B9 ? ? ? ? E8"
local MENU_ITEM_MOUSE = { 0x19, { 0xB9 } }
local MENU_ITEM_IS_INSIDE = 0x1E
local MOUSE_LEFT_CLICK = 0x34            -- set for the frame in which the left button went down

-- The Save dialog's file name box renderer: the pencil and the text drawing.
local AOB_NAME_BOX = "A1 ? ? ? ? 8B 0D ? ? ? ? 8B 15 ? ? ? ? 56 57 6A 05 03 C8 51 8B 0D ? ? ? ? 03 "
  .. "D1 52 50 51 B9 ? ? ? ?"
local NAME_BOX_PENCIL = { 0x23, { 0xB9 } }
local NAME_BOX_ITEM_X = { 0x18, { 0x8B, 0x0D } }   -- ButtonX: where the item being drawn sits
local NAME_BOX_ITEM_Y = { 0x00, { 0xA1 } }
local NAME_BOX_DRAW_COLOUR_BOX = 0x69
local NAME_BOX_TEXT_MANAGER = { 0x9C, { 0xB9 } }
local NAME_BOX_SHADOWED_TEXT = 0xA1      -- call renderInGameTextWithShadow
local DRAW_COLOUR_BOX_SURFACE = 0x03     -- call setupPencilSurface
local DRAW_COLOUR_BOX_CLIP = 0x23        -- call setupPencil

-- The game's sprite fading tables, which the button blit mixes soft edges with.
local AOB_BLEND = "66 83 3D ? ? ? ? 00 75 05 E8 ? ? ? ? 8B C3 C1 E0 09 BA ? ? ? ? 2B D0 83 3D ? ? ? ? 00 8D 88"
local BLEND_READY_OPERAND = 3
local BLEND_BUILD_CALL = 0x0A
local BLEND_TABLES_OPERAND = 0x24
local BLEND_TOP_OPERAND = 0x15
local BLEND_LEVEL_SIZE = 0x200

-- Where the tool sits in the panel (800 x 600 layout, the game shifts it with the panel). The
-- list runs down the left under the building's name, clear of the gate buttons (200, 535);
-- the arrows sit between the gate buttons and the help button, under the Repair button
-- (340, 466) and left of the health display.
local LIST_X, LIST_Y, LIST_W, LINE = 20, 500, 170, 16
-- The list: two columns of five short rows.
local MAX_ROWS, ROWS_PER_COLUMN, COLUMN_W, ROW_H = 10, 5, 88, 13
local SAVE_X, SAVE_Y, SAVE_W = 20, 570, 50
local STEP_X, STEP_Y, STEP_W = 80, 570, 100
local ARROW_SIZE = 24
local ARROW_PLACES = { { 368, 503 }, { 368, 559 }, { 340, 531 }, { 396, 531 } }   -- up down left right
local ARROW_NAMES = { "up", "down", "left", "right" }
local STEPS = { 1, 5, 20 }
local TYPE_COUNT = 128                   -- building types the "no overlays" line can name
local COLOUR = 0xB8EEFB                  -- the panel's own beige (BGR)
local PICKED_COLOUR = 0x00FFFF           -- yellow
local FONT = 0x12

local SCRIPT = [[
pushfd
pushad
cmp dword [STATE],0
je done
cmp dword [V_VIEW],0
je done
lea ebx,[ebp+BUILDINGS]
cmp dword [ebx+BSHOWN],0
je done
mov eax,[ebx+FRAME0]
or eax,[ebx+FRAME1]
or eax,[ebx+FRAME2]
or eax,[ebx+FRAME3]
je done
movzx eax,word [ebx+BTYPE]
mov [SCRATCH],eax
mov dword [SCRATCH+4],-1
mov eax,[esp+0x50]
mov [SCRATCH+16],eax
xor eax,eax
cmp word [ebx+VARIATION],VARIATION_X
sete al
mov ecx,[MAP_ORIENTATION]
cmp ecx,2
je flip
cmp ecx,6
jne keep
flip:
xor eax,1
keep:
mov [SCRATCH+8],eax
movzx eax,word [ebx+GATE_STATE]
and eax,3
mov [SCRATCH+12],eax
mov ecx,RECORDS
mov edx,[STATE]
next:
mov eax,[SCRATCH]
cmp eax,[ecx+R_TYPE]
jne skip
call picked_here
je draw
mov eax,[ecx+R_UNITS]
cmp eax,2
je units_ok
mov eax,HOVER_ONLY
test eax,eax
jne by_mouse
cmp dword [SCRATCH+4],-1
jne occupancy_known
call UNITS_HERE
mov [SCRATCH+4],eax
occupancy_known:
mov eax,[SCRATCH+4]
jmp occupancy_test
by_mouse:
call HOVERED
occupancy_test:
cmp eax,[ecx+R_UNITS]
jne skip
units_ok:
mov eax,[ecx+R_ENTRANCE]
test eax,eax
je entrance_ok
dec eax
cmp eax,[SCRATCH+8]
jne skip
entrance_ok:
mov eax,[ecx+R_GATE]
push ecx
mov ecx,[SCRATCH+12]
shr eax,cl
pop ecx
test al,1
je skip
draw:
cmp dword [ecx+R_UNITS],0
jne roof_noted
push eax
push edx
mov eax,[SCRATCH+16]
cmp eax,MAX_BUILDINGS
jae roof_noted_pop
mov edx,[FRAME]
mov [ROOF_SHOWN+eax*4],edx
roof_noted_pop:
pop edx
pop eax
roof_noted:
mov eax,TILE_STRIPS
test eax,eax
je whole_picture
call REMEMBER
jmp picture_done
whole_picture:
cmp dword [PIXEL_FORMAT],0x565
mov eax,[ecx+R_DATA565]
je picture_ready
mov eax,[ecx+R_DATA555]
picture_ready:
call drawit
picture_done:
call picked_here
jne skip
cmp dword [PIXEL_FORMAT],0x565
mov eax,[ecx+R_OUT565]
je frame_ready
mov eax,[ecx+R_OUT555]
frame_ready:
call drawit
skip:
add ecx,RECORD_SIZE
dec edx
jne next
done:
mov eax,CALLS_DRAW
test eax,eax
je no_calls
cmp dword [CALL_COUNT],0
je no_calls
mov eax,[esp+0x50]
call CALLS_DRAW
no_calls:
popad
popfd
ORIGINAL
jmp RESUME
picked_here:
cmp dword [STATE+4],0
je not_picked
cmp ecx,[STATE+8]
jne not_picked
mov eax,[SCRATCH+16]
cmp eax,[SELECTED]
ret
not_picked:
or eax,1
ret
drawit:
push edx
push ecx
push eax
push dword [ecx+R_H]
push dword [ecx+R_W]
mov eax,esi
add eax,[ecx+R_Y]
push eax
mov eax,edi
add eax,[ecx+R_X]
push eax
mov ecx,RENDER_CORE
mov eax,BLIT
call eax
pop ecx
pop edx
ret
]]

-- "Is anyone but the lord on this building?" (ebx = the building), its own assembly: UCP gives
-- FASM 64 KB for source, symbols and output, and the main script is close to that already.
local UNITS_SCRIPT = [[
push esi
push edi
push ebp
push ecx
push edx
xor eax,eax
mov esi,[ebx+B_SIZE]
test esi,esi
jle u_out
mov [SCRATCH+20],esi
movsx ebp,word [ebx+B_X]
movsx edi,word [ebx+B_Y]
lea edi,[edi+edi*2]
lea edi,[edi*4+TRANSLATE]
u_row:
mov edx,[edi]
add edx,ebp
lea edx,[edx*2+UNIT_TILES]
mov ecx,esi
u_column:
movsx eax,word [edx]
mov dword [SCRATCH+28],64
u_chain:
test eax,eax
je u_next_tile
dec dword [SCRATCH+28]
je u_next_tile
imul eax,eax,UNIT_SIZE
cmp word [eax+UNIT_TYPE],LORD
jne not_lord
cmp dword [SCRATCH],KEEP_FIRST
jb not_lord
cmp dword [SCRATCH],KEEP_LAST
jbe u_next_unit
not_lord:
cmp byte [eax+UNIT_PASSAGE],0
jne u_next_unit
mov [SCRATCH+24],eax
movsx eax,word [eax+UNIT_OWNER]
cmp dword [eax*4+PLAYER_IDS],-1
jne u_found
mov eax,[SCRATCH+24]
u_next_unit:
movsx eax,word [eax+UNIT_NEXT]
jmp u_chain
u_next_tile:
add edx,2
dec ecx
jne u_column
add edi,12
dec dword [SCRATCH+20]
jne u_row
xor eax,eax
jmp u_out
u_found:
mov eax,1
u_out:
pop edx
pop ecx
pop ebp
pop edi
pop esi
ret
]]

local function log(level, text)
  if _G.log ~= nil then
    _G.log(level, text)
  end
end

local function validateSettings(config)
  local valid = {}
  for group, defaults in pairs(DEFAULTS) do
    local section = config[group]
    if section ~= nil and type(section) ~= "table" then
      log(ERROR, "Building Overlays: invalid " .. group .. " settings type.")
    elseif section then
      valid[group] = {}
      for name, default in pairs(defaults) do
        local value = section[name]
        if value ~= nil and type(value) ~= type(default) then
          log(ERROR, "Building Overlays: invalid " .. group .. "." .. name .. " setting type.")
        else
          valid[group][name] = value
        end
      end
    end
  end
  return valid
end

local function setting(config, group, name)
  local section = config[group]
  if section and section[name] ~= nil then return section[name] end
  return DEFAULTS[group] and DEFAULTS[group][name] or false
end

local function scan(pattern, purpose)
  local found, address = pcall(core.AOBScan, pattern)
  if not found then error(purpose .. " not found", 0) end
  return address
end

local function expectBytes(address, bytes, purpose)
  for index, byte in ipairs(bytes) do
    if (core.readByte(address + index - 1) & 0xFF) ~= byte then
      error(purpose .. " is not the code this module knows")
    end
  end
end

local function readOperand(base, site, purpose)
  expectBytes(base + site[1], site[2], purpose)
  return core.readInteger(base + site[1] + #site[2])
end

-- Game calls another module wrapped before this module installs (Map Weather's night):
-- wrapper -> the routine the call went to. Sites are told apart by that routine; their calls keep
-- going through the wrapper.
local wrappedCalls = {}

local function unwrapCall(target)
  return wrappedCalls[target & 0xFFFFFFFF] or target
end

local function readCallTarget(base, offset, purpose)
  expectBytes(base + offset, { 0xE8 }, purpose)
  return unwrapCall(base + offset + 5 + core.readInteger(base + offset + 1))
end

local function readFile(folder, name)
  local file = io.open(folder .. name, "rb")
  if file == nil then
    return nil
  end
  local data = file:read("a")
  file:close()
  return data
end

---FASM gets a fixed 64 KB for source, symbols and output: only pass what a script uses.
local function assemble(script, values)
  local used = {}
  for name, value in pairs(values) do
    if script:find("%f[%w_]" .. name .. "%f[^%w_]") then
      used[name] = value
    end
  end
  return core.allocateAssembly(script, used)
end

---------------------------------------------------------------------------------------
-- Pictures
---------------------------------------------------------------------------------------

---Packs a picture in the game's TGX layout: per row runs of see-through pixels (0x20 + n-1),
---runs of pixels (n-1, then n 16 bit colours) and a row end (0x80). Alpha below 128 is
---see-through, the rest is opaque.
local function packTgx(width, height, pixels, is565)
  local out = {}
  for y = 0, height - 1 do
    local row = y * width
    local x = 0
    while x < width do
      local solid = pixels[row + x + 1][4] >= 128
      local n = 1
      while x + n < width and n < 32 and (pixels[row + x + n + 1][4] >= 128) == solid do
        n = n + 1
      end
      if solid then
        out[#out + 1] = n - 1
        for k = 0, n - 1 do
          local p = pixels[row + x + k + 1]
          local value
          if is565 then
            value = ((p[1] >> 3) << 11) | ((p[2] >> 2) << 5) | (p[3] >> 3)
          else
            value = ((p[1] >> 3) << 10) | ((p[2] >> 3) << 5) | (p[3] >> 3)
          end
          out[#out + 1] = value & 0xFF
          out[#out + 1] = value >> 8
        end
      else
        out[#out + 1] = 0x20 | (n - 1)
      end
      x = x + n
    end
    out[#out + 1] = 0x80
  end
  return out
end

---A two pixel wide bright frame the size of a picture, as pixels for packTgx.
local function framePixels(width, height)
  local pixels = {}
  for y = 0, height - 1 do
    for x = 0, width - 1 do
      local edge = x < 2 or y < 2 or x >= width - 2 or y >= height - 2
      pixels[y * width + x + 1] = edge and { 255, 0, 255, 255 } or { 0, 0, 0, 0 }
    end
  end
  return pixels
end

---A chevron arrow button, ARROW_SIZE square, pointing the given way.
local function arrowPixels(direction, hovered)
  local size = ARROW_SIZE
  local a, b, c               -- the two strokes: a to b and b to c
  if direction == "left" then
    a, b, c = { 16, 4 }, { 8, 12 }, { 16, 20 }
  elseif direction == "right" then
    a, b, c = { 8, 4 }, { 16, 12 }, { 8, 20 }
  elseif direction == "up" then
    a, b, c = { 4, 16 }, { 12, 8 }, { 20, 16 }
  else
    a, b, c = { 4, 8 }, { 12, 16 }, { 20, 8 }
  end
  local function distance(px, py, p, q)
    local dx, dy = q[1] - p[1], q[2] - p[2]
    local t = ((px - p[1]) * dx + (py - p[2]) * dy) / (dx * dx + dy * dy)
    t = math.max(0, math.min(1, t))
    local nx, ny = p[1] + t * dx - px, p[2] + t * dy - py
    return math.sqrt(nx * nx + ny * ny)
  end
  local fill = hovered and { 255, 220, 0, 255 } or { 40, 90, 255, 255 }
  local edge = { 10, 10, 50, 255 }
  local back = { 60, 50, 40, 160 }
  local pixels = {}
  for y = 0, size - 1 do
    for x = 0, size - 1 do
      local d = math.min(distance(x + 0.5, y + 0.5, a, b), distance(x + 0.5, y + 0.5, b, c))
      pixels[y * size + x + 1] = d <= 1.7 and fill or d <= 2.7 and edge or back
    end
  end
  return pixels
end

local function store(bytes)
  local address = core.allocate(#bytes, true)
  core.writeBytes(address, bytes)
  return address
end

---A picture in the layout the panel's blit reads: +0 width, +4 height, +8 RGB565, +0xC RGB555,
---+0x10 one alpha byte per pixel.
local function storeBlitPicture(width, height, pixels)
  local count = width * height
  local base = core.allocate(0x14 + count * 5, true)
  local rgb565, rgb555, mask = {}, {}, {}
  for index = 1, count do
    local p = pixels[index]
    local r, g, b = p[1], p[2], p[3]
    local value565 = ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)
    local value555 = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
    rgb565[index * 2 - 1], rgb565[index * 2] = value565 & 0xFF, value565 >> 8
    rgb555[index * 2 - 1], rgb555[index * 2] = value555 & 0xFF, value555 >> 8
    mask[index] = p[4]
  end
  core.writeInteger(base, width)
  core.writeInteger(base + 4, height)
  core.writeInteger(base + 8, base + 0x14)
  core.writeInteger(base + 0xC, base + 0x14 + count * 2)
  core.writeInteger(base + 0x10, base + 0x14 + count * 4)
  core.writeBytes(base + 0x14, rgb565)
  core.writeBytes(base + 0x14 + count * 2, rgb555)
  core.writeBytes(base + 0x14 + count * 4, mask)
  return base
end

---What the panel list shows for an overlay (12 characters fit): "large_gatehouse_left" -> "LG left".
local function shortLabel(name)
  local words = {}
  for word in tostring(name):gmatch("[^_%s]+") do
    words[#words + 1] = word
  end
  local label = table.concat(words, " ")
  if #label > 12 and #words > 1 then
    local initials = {}
    for index = 1, #words - 1 do
      initials[#initials + 1] = words[index]:sub(1, 1):upper()
    end
    label = table.concat(initials) .. " " .. words[#words]
  end
  return label:sub(1, 12)
end

local function storeString(text)
  local address = core.allocate(#text + 1, true)
  core.writeString(address, text)
  return address
end

local function loadPicture(folder, name)
  local data = readFile(folder, name .. ".png")
  if data == nil then
    return nil, "not found"
  end
  local ok, width, height, pixels = pcall(png.decode, data)
  if not ok then
    return nil, (tostring(width):gsub("^.-:%d+: ", ""))
  end
  return { width = width, height = height, pixels = pixels }
end

---------------------------------------------------------------------------------------
-- The game's own overlay pictures
---------------------------------------------------------------------------------------

-- Every picture renderGmOverlayBuilding (and its second half for some towers) draws goes
-- through a `call` to one of four picture routines. Each of those calls gets a thunk of its own
-- that adds that picture's offset (a pseudo record: R_X / R_Y, its name, R_SEEN) to the x / y
-- it passes, and stamps the record when it draws for the selected building, so the panel can
-- list the pictures a building really uses. When and whether a picture is drawn stays the
-- game's own business. The calls are numbered in code order ("Game #n"); that number is what
-- the saved files use, and it is the same in both executables.
local F1_AOB = "83 EC 18 8B 4C 24 28 53 55 8B 6C 24 24 69 ED 2C 03 00 00"   -- renderGmOverlayBuilding
local F2_AOB = "51 8B 4C 24 08 53 55 56 8B F1 69 F6 2C 03 00 00 0F BF 86"   -- its second half
local R_SEEN = R_TYPE                    -- a pseudo record has no type: the frame it was drawn in
local RENDER_GM_BLEND, RENDER_GM_ALPHA, RENDER_GM_ANIMATION_CALL = 0x90, 0x4B0, 0x7F
local RENDER_GM_FIRST_FRAMES, RENDER_GM_WIDTHS = 0x0C, 0x43   -- operands inside renderGM
local RENDER_GM_OFFSETS = 0x24          -- mov edx, [eax*4 + image offsets]
local FIRST_TOWER, LAST_TOWER = 74, 78   -- lookout tower .. round tower
-- Keeps (41..44) and gate buildings (45..49) and the towers lose their game overlay pictures in
-- the V view, where the game lowers the buildings.
local CASTLE_FIRST, CASTLE_LAST = 41, 49
-- The game's own pictures drawn tile by tile: keeps from the manor house on, gate buildings and
-- towers. Their cuts (strips per picture and phase) are made the first time they are drawn.
local STRIP_FIRST, MAX_IMAGES = 40, 65536   -- the game numbers its pictures up to ~56000; body_gate starts near 43700
local B_ROOF = 0x60                      -- a tower's roof picture
local STUB_SIZE, INFO_SIZE = 10, 0x20    -- push info / jmp COMMON; info per call
local I_TARGET, I_XO, I_YO, I_RECORDS, I_PLAIN = 0, 4, 8, 0xC, 0x10

-- Every hooked call: `push info / jmp COMMON`. COMMON finds the record for this call and the
-- building's type (each building type has its own offsets), stamps it when the selected
-- building is drawn, adds the offset to x / y, and in "only while the mouse is on it" mode
-- decides a tower's roof (hidden only under the mouse) and crenellations (hidden when the
-- game's troop check said so, GATED). A roof hidden under the mouse still flips the game's
-- marker pixel when the mouse is inside it, so the game keeps seeing the tower under the
-- mouse and the roof does not flicker. Then it jumps to the real picture routine.
local SITE_COMMON = [[
push eax
push edx
push ecx
mov ecx,[esp+12]
mov eax,[CURRENT]
imul eax,eax,BUILDING_SIZE
add eax,BUILDINGS
movzx edx,word [eax+BTYPE]
cmp edx,TYPE_COUNT
jae s_go
push eax
imul edx,edx,RECORD_SIZE
add edx,[ecx+I_RECORDS]
mov eax,[CURRENT]
cmp eax,[SELECTED]
jne s_unseen
mov eax,[PANEL_FRAME]
mov [edx+R_SEEN],eax
s_unseen:
push ebx
mov ebx,[edx+R_X]
mov eax,[ecx+I_XO]
add [esp+eax],ebx
mov ebx,[edx+R_Y]
mov eax,[ecx+I_YO]
add [esp+eax],ebx
pop ebx
cmp dword [V_VIEW],0
jne s_normal_view
cmp dword [ecx+I_PLAIN],1
jne s_normal_view
mov eax,[esp]
movzx eax,word [eax+BTYPE]
cmp eax,CASTLE_FIRST
jb s_normal_view
cmp eax,CASTLE_LAST
jbe s_skip
cmp eax,FIRST_TOWER
jb s_normal_view
cmp eax,LAST_TOWER
jbe s_skip
s_normal_view:
mov eax,HOVER_ONLY
test eax,eax
je s_draw
cmp dword [ecx+I_PLAIN],1
jne s_draw
mov eax,[esp]
movzx edx,word [eax+BTYPE]
cmp edx,FIRST_TOWER
jb s_draw
cmp edx,LAST_TOWER
ja s_draw
mov eax,[CURRENT]
cmp eax,MAX_BUILDINGS
jae s_wall
mov eax,[ROOF_CACHE+eax*4]
test eax,eax
je s_wall
cmp eax,[esp+0x1C]
jne s_wall
mov eax,[CURRENT]
cmp eax,[LAST_HOVER]
je s_roof_hidden
mov edx,[VIEWPORT]
test edx,edx
je s_draw
cmp eax,[edx+VP_HOVER]
je s_roof_hidden
push edx
mov edx,[FRAME]
mov [ROOF_SHOWN+eax*4],edx
pop edx
jmp s_draw
s_wall:
cmp dword [GATED],0
jne s_skip
s_draw:
mov eax,TILE_STRIPS
test eax,eax
je s_whole
call STRIP_GAME
cmp eax,1
je s_skip
cmp eax,2
je s_skip_faded
s_whole:
add esp,4
s_go:
mov eax,[ecx+I_TARGET]
mov [esp+12],eax
pop ecx
pop edx
pop eax
ret
s_roof_hidden:
mov eax,[VIEWPORT]
test eax,eax
je s_skip
push ebx
push esi
push edi
mov esi,[esp+0x24]
mov esi,[FIRST_FRAMES+esi*4]
add esi,[esp+0x28]
dec esi
shl esi,4
movsx ebx,word [WIDTHS+esi]
movsx esi,word [WIDTHS+esi+2]
mov edi,[eax+VP_MOUSE_X]
add edi,[MOUSE_X]
mov edx,[eax+VP_MOUSE_Y]
add edx,[MOUSE_Y]
mov eax,[esp+0x2C]
mov ecx,[esp+0x30]
cmp dword [ZOOMED_OUT],0
je s_full
sar eax,1
sar ecx,1
shr ebx,1
shr esi,1
s_full:
sub edi,eax
sub edx,ecx
cmp edi,ebx
jae s_outside
cmp edx,esi
jae s_outside
mov eax,[VIEWPORT]
mov eax,[eax+0x74]
xor word [eax],0x5A5A
s_outside:
pop edi
pop esi
pop ebx
s_skip:
add esp,4
pop ecx
pop edx
pop eax
add esp,4
ret 0x10
s_skip_faded:
add esp,4
pop ecx
pop edx
pop eax
add esp,4
ret 0x14
]]

-- With a mangonel or tower ballista standing on a tower its roof is gone, as the game has it. A
-- tower that had troops on it before its roof was ever seen gets the roof its type is built
-- with (the lookout tower's and the square tower's builders write it; ROOF_DEFAULTS).
-- A tower's roof picture number: while troops are on the tower (hasUnitsOntop, +0x2F8) the game
-- sets it to 0, or for the lookout tower to an open top, which is how the roof goes away. So in
-- "only while the mouse is on it" mode the reads of it in the overlay drawing go through
-- strips.ROOF_READ, which remembers the roof of the empty tower per building and hands that back while
-- troops are up there. COMMON then hides it only under the mouse.
local B_ON_TOP = 0x2F8
local MAX_BUILDINGS = 2048             -- the game has room for 2000

local startup = {}

-- Tile lookup in renderMap: reads buildingLayer, unitLayer, entityLayer and buildingLayer again.
function startup.findBuildingLayer()
  local site = scan("33 ED 89 6E 48 0F BF 0C 7D ? ? ? ? 89 4E 18 "
    .. "0F BF 0C 7D ? ? ? ? 89 4E 20 0F BF 0C 7D ? ? ? ? 89 4E 24 "
    .. "0F B7 0C 7D ? ? ? ? 33 DB 66 3B CD", "the building layer")
  local layer = core.readInteger(site + 9) & 0xFFFFFFFF
  if (core.readInteger(site + 42) & 0xFFFFFFFF) ~= layer then
    error("the building layer is not the code this module knows", 0)
  end
  return layer
end

function startup.resolveRoofDefaults(buildings)
  local defaults = {}
  local roofField = (buildings + B_ROOF) & 0xFFFFFFFF
  for _, roof in ipairs({
    { 74, "Lookout tower", "C7 81 ? ? ? ? 7D 00 00 00 C7 81 ? ? ? ? 7C 00 00 00", 10, 0x81 },
    { 77, "Square tower", "C7 86 ? ? ? ? 7A 00 00 00", 0, 0x86 },
  }) do
    local purpose = roof[2] .. " roof default"
    local site = scan(roof[3], purpose) + roof[4]
    if (readOperand(site, { 0, { 0xC7, roof[5] } }, purpose) & 0xFFFFFFFF) ~= roofField then
      error(purpose .. " does not write the roof field", 0)
    end
    defaults[roof[1]] = core.readInteger(site + 6)
  end
  return defaults
end

-- Interface and Visual Fixes' tower-door feature redirects all five calls to one wrapper.
startup.DOOR_CALLS = {
  "DC 52 50 6A 36 B9 ? ? ? ? E8 ? ? ? ? 8B 86 ? ? ? ? 85 C0 0F 84 ? ? ? ? 83 C7 8F 57 83 C5 20",
  "DC 52 50 6A 36 B9 ? ? ? ? E8 ? ? ? ? 8B 86 ? ? ? ? 85 C0 0F 84 ? ? ? ? 83 C7 89 57 83 C5 2E",
  "CC 52 50 6A 36 B9 ? ? ? ? E8 ? ? ? ? 8B 86 ? ? ? ? 85 C0 0F 84 ? ? ? ? 83 C7 83 57 83 C5 30",
  "CD 52 50 6A 36 B9 ? ? ? ? E8 ? ? ? ? 8B 86 ? ? ? ? 85 C0 0F 84 ? ? ? ? 83 C7 84 57 83 C5 31",
  "03 D5 52 51 50 B9 ? ? ? ? E8 ? ? ? ? 66 83 BE ? ? ? ? 31 75 0A B9 ? ? ? ? E8 ? ? ? ? 5F 5E",
}
-- Interface and Visual Fixes is active with tower-door-height on (the options UCP hands it)
function startup.doorHeightOn()
  if not (modules and modules["interface-visual-fixes"]) or type(configFinal) ~= "table" then return false end
  for key, options in pairs(configFinal) do
    if type(key) == "string" and key:match("^interface%-visual%-fixes%-%d") and type(options) == "table"
        and options["tower-door-height"] == true then
      return true
    end
  end
  return false
end
function startup.resolveDoorCalls(target, renderCore, renderGm)
  local sites = {}
  for _, pattern in ipairs(startup.DOOR_CALLS) do
    local site = scan(pattern, "the Interface and Visual Fixes tower-door call")
    if (readOperand(site, { 5, { 0xB9 } }, "the tower-door texture core") & 0xFFFFFFFF) ~= renderCore
        or (readCallTarget(site, 10, "the tower-door drawing") & 0xFFFFFFFF) ~= target then
      error("unrecognized building picture redirect", 0)
    end
    sites[site + 10] = true
  end
  -- pushfd; pushad; sub esp,32; cmp dword [esp+72],54; jne finish
  expectBytes(target, { 0x9C, 0x60, 0x83, 0xEC, 0x20, 0x83, 0x7C, 0x24, 0x48, 0x36, 0x0F, 0x85 },
    "the Interface and Visual Fixes tower-door wrapper")
  local finish = target + 16 + core.readInteger(target + 12)
  if finish <= target or finish >= target + 1024 then error("unrecognized tower-door wrapper exit", 0) end
  -- The native tail call or the wrapper's own ret 16 consumes the four picture arguments.
  expectBytes(finish, { 0x83, 0xC4, 0x20, 0x61, 0x9D, 0xE9 }, "the tower-door wrapper exit")
  if (finish + 10 + core.readInteger(finish + 6)) & 0xFFFFFFFF ~= renderGm then
    error("the tower-door wrapper does not return to the picture renderer", 0)
  end
  expectBytes(finish + 10, { 0x83, 0xC4, 0x20, 0x61, 0x9D, 0xC2, 0x10, 0x00 },
    "the tower-door wrapper return")
  return sites
end

local sites = {}                         -- { records (type 0), number }

local function bytesOf(value)
  value = value & 0xFFFFFFFF
  return value & 0xFF, (value >> 8) & 0xFF, (value >> 16) & 0xFF, (value >> 24) & 0xFF
end

---A cdecl function with no arguments that runs `callback` in lua (UCP's own detour trick).
local function luaFunction(purpose, callback)
  local pad = core.allocateCode({ 0x90, 0x90, 0x90, 0x90, 0x90, 0xC3 })
  core.detourCode(function(registers)
    local ok, message = pcall(callback)
    if not ok then
      log(WARNING, string.format("%s failed: %s", purpose, tostring(message)))
    end
    return registers
  end, pad, 5)
  return pad
end

local function commitPatches(patches)
  for _, patch in ipairs(patches) do
    patch.code = core.compile(patch.code, patch.address)
    patch.original = core.readBytes(patch.address, #patch.code)
  end
  local attempted = 0
  local ok, problem = pcall(function()
    for index, patch in ipairs(patches) do
      attempted = index
      core.writeCode(patch.address, patch.code, false)
    end
  end)
  if not ok then
    local restored = true
    for index = attempted, 1, -1 do
      local patch = patches[index]
      if not pcall(core.writeCode, patch.address, patch.original, false) then restored = false end
    end
    local reason = restored and "" or " Some game code could not be restored."
    error(tostring(problem) .. reason, 0)
  end
end

local function installSites(tail, renderGm, values, prepareVanillaOverlays)
  local f1 = scan(F1_AOB, "the building overlay drawing")
  local f2 = scan(F2_AOB, "the building overlay drawing (towers)")
  local f2End = f2
  while f2End < f1 do
    local a, b = core.readByte(f2End) & 0xFF, core.readByte(f2End + 1) & 0xFF
    if (a == 0x90 and b == 0x90) or (a == 0xCC and b == 0xCC) then
      break
    end
    f2End = f2End + 1
  end
  -- target -> offsets of x and y on COMMON's stack while it adjusts them (five dwords pushed
  -- above the return address), and whether a skipped call has to clean 0x10 bytes (renderGM)
  local targets = {
    [renderGm] = { 0x24, 0x28, 1 },
    [renderGm + RENDER_GM_BLEND] = { 0x24, 0x28, 2 },
    [renderGm + RENDER_GM_ALPHA] = { 0x24, 0x28, 0 },
    [readCallTarget(renderGm, RENDER_GM_ANIMATION_CALL, "the animation drawing")] = { 0x1C, 0x20, 0 },
  }
  local imageStart, imageEnd = ucp.internal.getMainImageRange()
  local doorSites, doorTarget
  local found, patches, recordsBySite = {}, {}, {}
  -- Interface and Visual Fixes checks the game's five tower-door calls when it installs and then
  -- redirects them: with its tower-door-height on, they are wrapped once every module has installed
  local lateDoors, late = {}, {}
  if startup.doorHeightOn() then
    for _, pattern in ipairs(startup.DOOR_CALLS) do
      local ok, site = pcall(scan, pattern, "a tower-door call")
      if not ok then
        lateDoors = {}
        log(ERROR, "Tower doors with Interface and Visual Fixes are off: " .. tostring(site))
        break
      end
      lateDoors[site + 10] = true
    end
  end
  for _, range in ipairs({ { f2, f2End }, { f1, tail } }) do
    local address = range[1]
    while address <= range[2] - 5 do
      if (core.readByte(address) & 0xFF) == 0xE8 then
        local target = (address + 5 + core.readInteger(address + 1)) & 0xFFFFFFFF
        local kind = targets[unwrapCall(target)]
        if kind == nil and (target < imageStart or target > imageEnd)
            and (core.readByte(address - 5) & 0xFF) == 0xB9
            and (core.readInteger(address - 4) & 0xFFFFFFFF) == values.RENDER_CORE then
          if not doorSites then
            doorSites, doorTarget = startup.resolveDoorCalls(target, values.RENDER_CORE, renderGm), target
          end
          if not doorSites[address] or target ~= doorTarget then error("unrecognized building picture redirect", 0) end
          kind = { 0x24, 0x28, 0 }
        end
        if kind ~= nil then
          found[#found + 1] = { address = address, target = target, kind = kind }
          address = address + 4
        end
      end
      address = address + 1
    end
  end
  values.CURRENT = core.allocate(4, true)
  values.PANEL_FRAME = core.allocate(4, true)
  core.writeInteger(values.PANEL_FRAME, 100)       -- so the zero stamps all count as old
  values.SITE_STRIDE = TYPE_COUNT * RECORD_SIZE
  values.SITES = core.allocate(math.max(#found, 1) * values.SITE_STRIDE, true)
  values.SITE_COUNT = #found
  values.FIRST_FRAMES = core.readInteger(renderGm + RENDER_GM_FIRST_FRAMES)
  values.WIDTHS = core.readInteger(renderGm + RENDER_GM_WIDTHS)
  values.FIRST_TOWER, values.LAST_TOWER, values.B_ROOF = FIRST_TOWER, LAST_TOWER, B_ROOF
  values.CASTLE_FIRST, values.CASTLE_LAST = CASTLE_FIRST, CASTLE_LAST
  values.STRIP_FIRST, values.MAX_IMAGES = STRIP_FIRST, MAX_IMAGES
  values.ANCHOR_X = core.allocate(4, true)
  values.CUT_IMAGE, values.CUT_PHASE = core.allocate(4, true), core.allocate(4, true)
  values.GM_OFFSETS = core.readInteger(renderGm + RENDER_GM_OFFSETS)
  values.CUT_CALL = core.allocate(4, true)
  values.GM_TYPES = (values.RENDER_CORE + 0x530) & 0xFFFFFFFF
  if values.TILE_STRIPS == 1 then
    values.CUTS = core.allocate(MAX_IMAGES * 16 * 4, true)
    values.LUA_CUT = luaFunction("cutting a game picture", function()
      local image, phase = core.readInteger(values.CUT_IMAGE), core.readInteger(values.CUT_PHASE)
      local slot = values.CUTS + (image * 16 + phase) * 4
      local ok, cut = pcall(function()
        local size = core.readInteger(values.DRAW_KIND) == 2 and 1 or 2
        return strips.cutGame(values, image, phase, store, size)
      end)
      if not ok then
        for p = 0, 15 do
          local s = values.CUTS + (image * 16 + p) * 4
          if core.readInteger(s) == 0 then core.writeInteger(s, -1) end
        end
        log(ERROR, string.format("Cutting game picture %d failed: %s", image, tostring(cut)))
        return
      end
      if cut == 0 then
        cut = -1     -- not cuttable: drawn whole from now on (the asm tests for 0 only)
      end
      core.writeInteger(slot, cut)
    end)
  else
    values.CUTS, values.LUA_CUT, values.SX, values.SY, values.REMEMBER_AT = 0, 0, 0, 0, 0
    values.DRAW_KIND, values.DRAW_ALPHA, values.DRAW_OWNER, values.DRAW_SPRITE = 0, 0, 0, 0
    values.OWNER_GLOBAL, values.SPRITE_GLOBAL = 0, 0
  end
  values.I_TARGET, values.I_XO, values.I_YO, values.I_RECORDS, values.I_PLAIN =
    I_TARGET, I_XO, I_YO, I_RECORDS, I_PLAIN
  values.TYPE_COUNT, values.R_SEEN = TYPE_COUNT, R_SEEN
  values.MAX_BUILDINGS = MAX_BUILDINGS
  values.ROOF_CACHE = core.allocate(MAX_BUILDINGS * 4, true)
  values.STRIP_GAME = values.TILE_STRIPS == 1 and assemble(strips.STRIP_GAME_SCRIPT, values) or 0
  local common = assemble(SITE_COMMON, values)
  local infos = core.allocate(math.max(#found, 1) * INFO_SIZE, true)
  local filler = {}
  for index = 1, math.max(#found, 1) * STUB_SIZE do
    filler[index] = 0xCC
  end
  local stubs = core.allocateCode(filler)
  for number, call in ipairs(found) do
    local records = values.SITES + (number - 1) * values.SITE_STRIDE
    local info = infos + (number - 1) * INFO_SIZE
    local stub = stubs + (number - 1) * STUB_SIZE
    local name = storeString(string.format("Game #%d", number))
    for kind = 0, TYPE_COUNT - 1 do
      core.writeInteger(records + kind * RECORD_SIZE + R_NAME, name)
    end
    core.writeInteger(info + I_TARGET, call.target)
    core.writeInteger(info + I_XO, call.kind[1])
    core.writeInteger(info + I_YO, call.kind[2])
    core.writeInteger(info + I_RECORDS, records)
    core.writeInteger(info + I_PLAIN, call.kind[3])
    local code = { 0x68 }
    for _, byte in ipairs({ bytesOf(info) }) do code[#code + 1] = byte end
    code[#code + 1] = 0xE9
    for _, byte in ipairs({ bytesOf(common - (stub + STUB_SIZE)) }) do code[#code + 1] = byte end
    core.writeCode(stub, code)
    if lateDoors[call.address] then
      late[#late + 1] = { address = call.address, stub = stub, info = info }
    else
      patches[#patches + 1] = { address = call.address + 1, code = { bytesOf(stub - (call.address + 5)) } }
    end
    recordsBySite[number] = { records = records, number = number }
  end
  for _, entry in ipairs({ { f1, strips.F1_ENTRY, 7 }, { f2, strips.F2_ENTRY, 5 } }) do
    local hook = core.allocateAssembly(entry[2], { CURRENT = values.CURRENT, GATED = values.GATED,
      ANCHOR_X = values.ANCHOR_X,
      RESUME = entry[1] + entry[3] })
    local code = { 0xE9, bytesOf(hook - (entry[1] + 5)) }
    for _ = 6, entry[3] do
      code[#code + 1] = 0x90
    end
    patches[#patches + 1] = { address = entry[1], code = code }
  end
  local reads, checks = 0, 0
  if values.HOVER_ONLY == 1 then
    local roofField = (values.BUILDINGS + B_ROOF) & 0xFFFFFFFF
    local defaults = core.allocate(TYPE_COUNT * 4, true)
    for kind, image in pairs(values.ROOF_DEFAULTS) do
      core.writeInteger(defaults + kind * 4, image)
    end
    local siegeValues = {}
    for key, value in pairs(values) do siegeValues[key] = value end
    siegeValues.SIEGE_SCRATCH = core.allocate(8, true)
    siegeValues.MANGONEL, siegeValues.TOWER_BALLISTA = 41, 61
    local siegeHere = assemble(strips.SIEGE_SCRIPT, siegeValues)
    local reader = assemble(strips.ROOF_READ, {
      ROOF_FIELD = roofField, TYPE_FIELD = (values.BUILDINGS + B_TYPE) & 0xFFFFFFFF,
      ON_TOP_FIELD = (values.BUILDINGS + B_ON_TOP) & 0xFFFFFFFF,
      FIRST_TOWER = FIRST_TOWER, LAST_TOWER = LAST_TOWER, CURRENT = values.CURRENT,
      MAX_BUILDINGS = MAX_BUILDINGS, ROOF_CACHE = values.ROOF_CACHE,
      ROOF_TYPE = core.allocate(4, true), ROOF_DEFAULTS = defaults, SIEGE_HERE = siegeHere,
      BUILDINGS = values.BUILDINGS,
    })
    for address = f1, tail - 6 do
      if (core.readByte(address) & 0xFF) == 0x8B and (core.readByte(address + 1) & 0xFF) == 0x85
          and (core.readInteger(address + 2) & 0xFFFFFFFF) == roofField then
        local code = { 0xE8, bytesOf(reader - (address + 5)) }
        code[#code + 1] = 0x90
        patches[#patches + 1] = { address = address, code = code }
        reads = reads + 1
      end
    end
    checks = prepareVanillaOverlays(tail, values, patches)
  end
  commitPatches(patches)
  if #late > 0 then
    hooks.registerHookCallback("afterInit", function()
      local ok, problem = pcall(function()
        local doorPatches, doors = {}, nil
        for _, call in ipairs(late) do
          local target = (call.address + 5 + core.readInteger(call.address + 1)) & 0xFFFFFFFF
          if target ~= (core.readInteger(call.info + I_TARGET) & 0xFFFFFFFF) then
            doors = doors or startup.resolveDoorCalls(target, values.RENDER_CORE, renderGm)
            if not doors[call.address] then error("unrecognized building picture redirect", 0) end
            core.writeInteger(call.info + I_TARGET, target)
            core.writeInteger(call.info + I_PLAIN, 0)
          end
          doorPatches[#doorPatches + 1] = { address = call.address + 1,
            code = { bytesOf(call.stub - (call.address + 5)) } }
        end
        commitPatches(doorPatches)
      end)
      if not ok then log(ERROR, "Moving the tower door overlays is off: " .. tostring(problem)) end
    end)
  end
  sites = recordsBySite
  log(INFO, string.format("%d of the game's own overlay pictures can be moved", #found))
  if values.HOVER_ONLY == 1 then
    log(INFO, string.format("tower roofs stay while troops are on them (%d reads)", reads))
    log(INFO, string.format("tower roofs hide only under the mouse, crenellations as the game says "
      .. "(%d checks changed)", checks))
  end
end

---A saved offset for one of the game's own pictures: { game = n, building = type, x, y }.
local function applyGameEntry(entry)
  local site = sites[math.tointeger(tonumber(entry.game) or 0)]
  local kind = math.tointeger(tonumber(entry.building) or -1)
  if site == nil or kind == nil or kind < 0 or kind >= TYPE_COUNT then
    log(WARNING, string.format("no game overlay #%s for building %s",
      tostring(entry.game), tostring(entry.building)))
    return
  end
  local record = site.records + kind * RECORD_SIZE
  core.writeInteger(record + R_X, math.tointeger(tonumber(entry.x) or 0) or 0)
  core.writeInteger(record + R_Y, math.tointeger(tonumber(entry.y) or 0) or 0)
end

---------------------------------------------------------------------------------------
-- The overlay table
---------------------------------------------------------------------------------------

local state            -- everything the running hook uses; nil until enable has hooked, false if it installed nothing
local overlays = {}    -- every overlay in the table, in record order
local pending = {}     -- plugin folders registered before enable finished
local loadedSources = {} -- folders already read (keys, to their packaged game entries, and in load order), so a plugin found by itself and also calling in counts once
local firstSource      -- the first plugin folder: the game pictures' offsets are saved there
local calibrationReady -- true once the user data folder is ready (afterInit)

---Adds one overlay (an entry of a plugin's overlays.lua) to the table the hook walks. `folder`
---is where its picture lives.
local function addOverlay(entry, folder, source)
  if type(entry.name) ~= "string" or type(entry.picture) ~= "string"
      or entry.picture == "" or entry.picture:find('[/\\:"<>|?*%c]') then
    log(WARNING, "invalid overlay name or picture in " .. folder)
    return
  end
  local existing
  for _, overlay in ipairs(overlays) do
    if overlay.name == tostring(entry.name) then
      existing = overlay
    end
  end
  if existing == nil and #overlays >= MAX_OVERLAYS then
    log(WARNING, "too many overlays; " .. tostring(entry.name) .. " skipped")
    return
  end
  local id = type(entry.building) == "number" and math.tointeger(entry.building) or BUILDINGS[entry.building]
  local picture, problem = loadPicture(folder, entry.picture or "")
  if id == nil or id < 0 or id >= TYPE_COUNT then
    log(WARNING, string.format("%s: unknown building %s; skipped",
      tostring(entry.name), tostring(entry.building)))
    return
  elseif picture == nil then
    log(WARNING, string.format("%s%s.png: %s; %s skipped", folder,
      tostring(entry.picture), problem, tostring(entry.name)))
    return
  end
  local entrance = ENTRANCES[entry.entrance or "any"] or 0
  local overlay = {
    name = tostring(entry.name), id = id, entrance = entry.entrance or "any",
    units = entry.units or "empty", gate = entry.gate or "any", picture = entry.picture,
    x = math.tointeger(tonumber(entry.x) or 0) or 0, y = math.tointeger(tonumber(entry.y) or 0) or 0,
    source = source,
  }
  local record
  if existing ~= nil then
    -- An overlay of the same name (a later plugin's version of it) takes over its record.
    for index, other in ipairs(overlays) do
      if other == existing then
        overlays[index] = overlay
      end
    end
    record = existing.record
    log(INFO, string.format("%s now comes from %s", overlay.name, folder))
  else
    overlays[#overlays + 1] = overlay
    record = state.records + (#overlays - 1) * RECORD_SIZE
  end
  overlay.record = record
  core.writeInteger(record + R_TYPE, id)
  core.writeInteger(record + R_UNITS, UNITS[overlay.units] or 0)
  core.writeInteger(record + R_ENTRANCE, entrance)
  core.writeInteger(record + R_GATE, GATES[overlay.gate] or 0xF)
  core.writeInteger(record + R_X, overlay.x)
  core.writeInteger(record + R_Y, overlay.y)
  core.writeInteger(record + R_W, picture.width)
  core.writeInteger(record + R_H, picture.height)
  local frame = framePixels(picture.width, picture.height)
  core.writeInteger(record + R_DATA565,
    store(packTgx(picture.width, picture.height, picture.pixels, true)))
  core.writeInteger(record + R_DATA555,
    store(packTgx(picture.width, picture.height, picture.pixels, false)))
  core.writeInteger(record + R_OUT565, store(packTgx(picture.width, picture.height, frame, true)))
  core.writeInteger(record + R_OUT555, store(packTgx(picture.width, picture.height, frame, false)))
  core.writeInteger(record + R_NAME, storeString(entry.label or shortLabel(overlay.name)))
  overlay.picture_ = picture
  strips.cut(record, picture, overlay.x, packTgx, store)
  -- Last, so the hook never sees a half written record.
  core.writeInteger(state.block, #overlays)
end

local function formatEntry(overlay)
  return overlayData.format({ name = overlay.name, building = overlay.id, picture = overlay.picture,
    entrance = overlay.entrance, units = overlay.units, gate = overlay.gate, x = overlay.x, y = overlay.y })
end

---Saves `entries` (overlays of the table, or entries of a data file) as the calibration of
---`folder` (nil: the module's).
local function writeEntries(folder, entries)
  local lines = { "return {" }
  for _, entry in ipairs(entries) do
    lines[#lines + 1] = entry.record and formatEntry(entry) or overlayData.format(entry)
  end
  lines[#lines + 1] = "}"
  local target, problem = overlayData.saveCalibration(folder, lines)
  if target == nil then
    log(WARNING, "could not save calibration: " .. tostring(problem))
    return false
  end
  return true
end

---Moves the overlays of `source` (nil: the module's file, game pictures only) and the game
---pictures to the spots in that source's saved calibration, or the game pictures to its
---packaged spots if it has none. A calibration read from the ucp folder is saved into the user
---data folder.
local function applyCalibration(source)
  local entries, legacy = overlayData.readCalibration(source,
    source == nil and MODULE_FOLDERS[1] .. "calibration.lua" or nil)
  if legacy then
    writeEntries(source, entries)
  end
  for _, entry in ipairs(entries or loadedSources[source] or {}) do
    if type(entry) == "table" and entry.game ~= nil then
      applyGameEntry(entry)
    elseif type(entry) == "table" then
      for _, overlay in ipairs(overlays) do
        if overlay.name == entry.name and overlay.source == source then
          overlay.x = math.tointeger(tonumber(entry.x) or 0) or 0
          overlay.y = math.tointeger(tonumber(entry.y) or 0) or 0
          core.writeInteger(overlay.record + R_X, overlay.x)
          core.writeInteger(overlay.record + R_Y, overlay.y)
          strips.cut(overlay.record, overlay.picture_, overlay.x, packTgx, store)
        end
      end
    end
  end
end

do
  local rejectedSources = {}

  ---`path` with UCP's path aliases resolved and ending in a slash, and the entries of its
  ---overlays.lua (nil when the reader rejects it).
  function startup.readSource(path)
    local folder = path
    if io.resolveAliasedPath ~= nil then
      local ok, resolved = pcall(io.resolveAliasedPath, path)
      if ok and type(resolved) == "string" and resolved ~= "" then
        folder = resolved
      end
    end
    folder = folder:gsub("\\", "/")
    if folder:sub(-1) ~= "/" then
      folder = folder .. "/"
    end
    local entries, problem = overlayData.read(folder .. "overlays.lua")
    if entries == nil then
      if not rejectedSources[folder] then
        rejectedSources[folder] = true
        log(ERROR, "Building overlays could not be loaded from " .. folder)
      end
      log(WARNING, "no readable overlay data in " .. folder .. ": " .. tostring(problem))
    end
    return folder, entries
  end
end

function startup.registerSource(folder, entries)
  if loadedSources[folder] then
    return
  end
  local other = overlayData.claim(folder)
  if other ~= nil then
    log(WARNING, "one overlay folder per plugin keeps its own calibration; "
      .. folder .. " ignored, " .. other .. " is registered")
    return
  end
  local games = {}
  loadedSources[folder] = games
  loadedSources[#loadedSources + 1] = folder
  firstSource = firstSource or folder
  for _, entry in ipairs(entries) do
    if type(entry) == "table" and entry.game ~= nil then
      games[#games + 1] = entry
      applyGameEntry(entry)
    else
      addOverlay(entry, folder, folder)
    end
  end
  if calibrationReady then
    applyCalibration(folder)
  end
  log(INFO, string.format("%d overlay(s) in total after %s", #overlays, folder))
end

---------------------------------------------------------------------------------------
-- The line-up tool in the building panel
---------------------------------------------------------------------------------------

---Save local calibration without modifying the installed module or texture packs.
local function writeCalibration()
  local bySource, sources, own = {}, {}, {}
  for _, overlay in ipairs(overlays) do
    overlay.x = core.readInteger(overlay.record + R_X)
    overlay.y = core.readInteger(overlay.record + R_Y)
    if bySource[overlay.source] == nil then
      bySource[overlay.source] = {}
      sources[#sources + 1] = overlay.source
    end
    table.insert(bySource[overlay.source], overlay)
  end
  -- The game's own pictures that were moved go with the first plugin's overlays (or the module's).
  local games = {}
  for _, site in ipairs(sites) do
    for kind = 0, TYPE_COUNT - 1 do
      local record = site.records + kind * RECORD_SIZE
      local x, y = core.readInteger(record + R_X), core.readInteger(record + R_Y)
      if x ~= 0 or y ~= 0 then
        games[#games + 1] = { game = site.number, building = kind, x = x, y = y }
      end
    end
  end
  if #games > 0 then
    local target = firstSource
    if target ~= nil and bySource[target] == nil then
      bySource[target] = {}
      sources[#sources + 1] = target
    end
    for _, game in ipairs(games) do
      table.insert(target and bySource[target] or own, game)
    end
  end
  local saved = true
  for _, source in ipairs(sources) do
    saved = writeEntries(source, bySource[source]) and saved
  end
  if #own > 0 then
    saved = writeEntries(nil, own) and saved
  end
  return saved
end

---What a click on the panel tool does (the assembly has already taken the click away).
local function onClick(ui)
  local kind = core.readInteger(ui.CLICK_KIND)
  local arg = core.readInteger(ui.CLICK_ARG)
  if kind == 1 then
    local on = not (core.readInteger(state.block + 4) ~= 0
      and core.readInteger(state.block + 8) == arg)
    core.writeInteger(state.block + 8, arg)
    core.writeInteger(state.block + 4, on and 1 or 0)
  elseif kind == 2 then
    local record = core.readInteger(state.block + 8)
    local step = STEPS[core.readInteger(ui.STEP_INDEX) + 1]
    local dx, dy = 0, 0
    if arg == 0 then dy = -step elseif arg == 1 then dy = step
    elseif arg == 2 then dx = -step else dx = step end
    core.writeInteger(record + R_X, core.readInteger(record + R_X) + dx)
    for _, overlay in ipairs(overlays) do
      if overlay.record == record and dx ~= 0 then
        strips.cut(record, overlay.picture_, core.readInteger(record + R_X), packTgx, store)
      end
    end
    core.writeInteger(record + R_Y, core.readInteger(record + R_Y) + dy)
  elseif kind == 3 then
    core.writeInteger(ui.STEP_INDEX, (core.readInteger(ui.STEP_INDEX) + 1) % #STEPS)
  end
  -- Every move is saved at once (and Save saves again), so nothing is lost on quitting; the
  -- label says whether the last write worked.
  if kind == 2 or kind == 4 then
    local ok, saved = pcall(writeCalibration)
    if not ok then
      log(WARNING, "saving failed: " .. tostring(saved))
    end
    core.writeInteger(ui.SAVE_LABEL, (ok and saved) and ui.SAVED_TEXT or ui.FAILED_TEXT)
  end
end


-- writeCodeInteger: the static item table lies in the exe image.
local function setField(item, offset, value)
  if core.readInteger(item + offset) ~= value then
    core.writeCodeInteger(item + offset, value)
  end
end

---The building panel's item table, its first every-frame item and its work status line.
local function findBuildingMenu()
  local constructor = scan(BUILDING_MENU[data.version.isExtreme() and 2 or 1], "the building menu initializer")
  local start = core.readInteger(constructor + 1)
  if start == 0 or core.readInteger(start + ITEM_TYPE) ~= TYPE_EVERY_FRAME then
    error("the building panel is not the one this module knows", 0)
  end
  local status, repair, common = nil, nil, true
  for index = 0, 399 do
    local item = start + ITEM_SIZE * index
    local kind = core.readInteger(item + ITEM_TYPE)
    if kind == TYPE_LAST then
      if status and repair then return start, status, core.readInteger(constructor + 6) end
      break
    end
    if kind == TYPE_BLOCK then common = false end
    if kind == 3 then
      local x, y = core.readInteger(item + ITEM_X), core.readInteger(item + ITEM_Y)
      if common and x == STATUS_LINE[1] and y == STATUS_LINE[2] then status = item end
      if x == 340 and y == 466 and core.readInteger(item + 0x0C) == 100
          and core.readInteger(item + 0x10) == 28 and core.readInteger(item + ITEM_SIZE) == 0x01000000 then
        if repair ~= nil then error("the building menu has multiple Repair buttons", 0) end
        repair = item
      end
    end
  end
  error("the building panel's Repair button or status line could not be verified", 0)
end

---Wraps the first every-frame item (clicks) and the work status line (drawing) in an item list.
local function wrapItems(items, originals, wrappers)
  local item, limit, frameDone = items, 4000, false
  while core.readInteger(item + ITEM_TYPE) ~= TYPE_LAST and limit > 0 do
    local kind = core.readInteger(item + ITEM_TYPE)
    if not frameDone and kind == TYPE_EVERY_FRAME
        and core.readInteger(item + ITEM_ACTION) == originals.frame then
      setField(item, ITEM_ACTION, wrappers.frame)
      frameDone = true
    elseif kind ~= TYPE_BLOCK and core.readInteger(item + ITEM_RENDER) == originals.render then
      setField(item, ITEM_RENDER, wrappers.render)
    end
    item = item + ITEM_SIZE
    limit = limit - 1
  end
end

local function installPanel(v)
  local start, status, menu = findBuildingMenu()
  local nameBox = scan(AOB_NAME_BOX, "the game's text drawing")
  local menuItem = scan(AOB_MENU_ITEM, "the menu item handler")
  local drawColourBox = readCallTarget(nameBox, NAME_BOX_DRAW_COLOUR_BOX, "the box drawing")
  local blend = scan(AOB_BLEND, "the game's sprite fading")

  local data = core.allocate(64, true)
  local ui = {
    SHOWN = data, PICKED_SHOWN = data + 1, ROW_COUNT = data + 4, CLICK_KIND = data + 8,
    CLICK_ARG = data + 12, STEP_INDEX = data + 16, ORIGINAL_RENDER = data + 20,
    ORIGINAL_FRAME = data + 24,
    ROWS = core.allocate(MAX_ROWS * 4, true),
    ROW_PLACES = core.allocate(MAX_ROWS * 8, true),
    ARROW_RECTS = core.allocate(4 * 16, true),
    ARROW_BASE = core.allocate(4 * 16, true),
    ORIGIN = core.allocate(8, true),
    ARROW_PICTURES = core.allocate(4 * 8, true),
    STEP_TEXTS = core.allocate(#STEPS * 4, true),
    SAVE_LABEL = core.allocate(4, true),
    SAVED_TEXT = storeString("Saved"),
    FAILED_TEXT = storeString("Save failed - see ucp3.log"),
  }
  for index, name in ipairs(ARROW_NAMES) do
    local rect = ui.ARROW_BASE + (index - 1) * 16
    core.writeInteger(ui.ARROW_RECTS + (index - 1) * 16 + 8, ARROW_SIZE)
    core.writeInteger(ui.ARROW_RECTS + (index - 1) * 16 + 12, ARROW_SIZE)
    core.writeInteger(rect, ARROW_PLACES[index][1])
    core.writeInteger(rect + 4, ARROW_PLACES[index][2])
    core.writeInteger(rect + 8, ARROW_SIZE)
    core.writeInteger(rect + 12, ARROW_SIZE)
    for hovered = 0, 1 do
      core.writeInteger(ui.ARROW_PICTURES + (index - 1) * 8 + hovered * 4,
        storeBlitPicture(ARROW_SIZE, ARROW_SIZE, arrowPixels(name, hovered == 1)))
    end
  end
  core.writeInteger(ui.SAVE_LABEL, storeString("Save"))
  ui.NO_OVERLAY_TEXTS = core.allocate(TYPE_COUNT * 4, true)
  for kind = 0, TYPE_COUNT - 1 do
    core.writeInteger(ui.NO_OVERLAY_TEXTS + kind * 4,
      storeString(string.format("No overlays yet (building %d)", kind)))
  end
  for index, step in ipairs(STEPS) do
    core.writeInteger(ui.STEP_TEXTS + (index - 1) * 4, storeString(string.format("Step: %d px", step)))
  end

  local w = {}
  for key, value in pairs(v) do w[key] = value end
  for key, value in pairs(ui) do w[key] = value end
  w.SCRATCH = core.allocate(64, true)
  w.PENCIL = readOperand(nameBox, NAME_BOX_PENCIL, "the pencil")
  w.BUTTON_X = readOperand(nameBox, NAME_BOX_ITEM_X, "the item position")
  w.BUTTON_Y = readOperand(nameBox, NAME_BOX_ITEM_Y, "the item position")
  w.STATUS_X, w.STATUS_Y = STATUS_LINE[1], STATUS_LINE[2]
  w.TEXT_MANAGER = readOperand(nameBox, NAME_BOX_TEXT_MANAGER, "the text drawing")
  w.SHADOWED_TEXT = readCallTarget(nameBox, NAME_BOX_SHADOWED_TEXT, "the text drawing")
  w.SETUP_SURFACE = readCallTarget(drawColourBox, DRAW_COLOUR_BOX_SURFACE, "the drawing surface")
  w.SETUP_PENCIL = readCallTarget(drawColourBox, DRAW_COLOUR_BOX_CLIP, "the clipping")
  w.MOUSE = readOperand(menuItem, MENU_ITEM_MOUSE, "the mouse")
  w.IS_INSIDE = readCallTarget(menuItem, MENU_ITEM_IS_INSIDE, "the mouse test")
  w.LEFT_CLICK = MOUSE_LEFT_CLICK
  w.BLEND_READY = core.readInteger(blend + BLEND_READY_OPERAND)
  w.BUILD_BLEND = readCallTarget(blend, BLEND_BUILD_CALL, "the blend tables")
  w.BLEND_TABLES = core.readInteger(blend + BLEND_TABLES_OPERAND)
  if core.readInteger(blend + BLEND_TOP_OPERAND) ~= w.BLEND_TABLES + 32 * BLEND_LEVEL_SIZE then
    error("the game's blend tables are not the ones this module knows")
  end
  w.BUILDING_SIZE, w.MAX_ROWS, w.TYPE_COUNT = BUILDING_SIZE, MAX_ROWS, TYPE_COUNT
  w.COLUMN_W, w.ROW_H, w.R_SEEN = COLUMN_W, ROW_H, R_SEEN
  for row = 0, MAX_ROWS - 1 do
    core.writeInteger(ui.ROW_PLACES + row * 8, LIST_X + (row // ROWS_PER_COLUMN) * (COLUMN_W + 2))
    core.writeInteger(ui.ROW_PLACES + row * 8 + 4, LIST_Y + (row % ROWS_PER_COLUMN) * ROW_H)
  end
  w.LIST_X, w.LIST_Y, w.LIST_W, w.LINE = LIST_X, LIST_Y, LIST_W, LINE
  w.SAVE_X, w.SAVE_Y, w.SAVE_W = SAVE_X, SAVE_Y, SAVE_W
  w.STEP_X, w.STEP_Y, w.STEP_W = STEP_X, STEP_Y, STEP_W
  w.COLOUR, w.PICKED_COLOUR, w.FONT = COLOUR, PICKED_COLOUR, FONT
  w.LUA_CLICK = luaFunction("the overlay panel", function() onClick(ui) end)
  local originals = {
    render = core.readInteger(status + ITEM_RENDER),
    frame = core.readInteger(start + ITEM_ACTION),
  }
  core.writeInteger(ui.ORIGINAL_RENDER, originals.render)
  core.writeInteger(ui.ORIGINAL_FRAME, originals.frame)
  w.BLIT = assemble(panel.blit, w)
  w.DRAW_BUTTON = assemble(panel.drawButton, w)
  local wrappers = {
    render = assemble(panel.render, w),
    frame = assemble(panel.click, w),
  }

  wrapItems(start, originals, wrappers)
  local function wrapLive()
    local items = core.readInteger(menu)
    if items ~= 0 and items ~= start then wrapItems(items, originals, wrappers) end
  end
  wrapLive()
  hooks.registerHookCallback("afterInit", wrapLive)
end

---------------------------------------------------------------------------------------
-- The game's own tower and keep overlays, in "only while the mouse is on it" mode
---------------------------------------------------------------------------------------

---Every `cmp dword [reg + building +0xB0], edx` (39 /r, 6 bytes) or `cmp dword [reg + that], 0`
---(83 /7 ib, 7 bytes) in the two overlay functions becomes a call that sets the flags as
---"empty" unless the mouse is on that building. Returns how many were changed.
local function prepareVanillaOverlays(tail, values, patches)
  local field = (values.BUILDINGS + B_OCCUPIED) & 0xFFFFFFFF
  local count = 0
  local address = tail - VANILLA_SEARCH
  while address < tail do
    local opcode = core.readByte(address) & 0xFF
    local modrm = core.readByte(address + 1) & 0xFF
    local size
    if opcode == 0x39 and (modrm & 0xC0) == 0x80 then
      size = 6
    elseif opcode == 0x83 and (modrm & 0xF8) == 0xB8 and (core.readByte(address + 6) & 0xFF) == 0 then
      size = 7
    end
    local register = size and REGISTERS[modrm & 7]
    if register ~= nil and (core.readInteger(address + 2) & 0xFFFFFFFF) == field then
      local bytes = {}
      for offset = 0, size - 1 do
        bytes[#bytes + 1] = string.format("0x%02X", core.readByte(address + offset) & 0xFF)
      end
      local script = strips.VANILLA_THUNK:gsub("REG", register)
      script = script:gsub("ORIGINAL", "db " .. table.concat(bytes, ","))
      local thunk = core.allocateAssembly(script, {
        TYPE_FIELD = (values.BUILDINGS + B_TYPE) & 0xFFFFFFFF, GATED = values.GATED,
        FIRST_TOWER = FIRST_TOWER, LAST_TOWER = LAST_TOWER,
      })
      local code = { 0xE8, core.itob(core.getRelativeAddress(address, thunk, -5)) }
      for _ = 6, size do
        code[#code + 1] = 0x90
      end
      patches[#patches + 1] = { address = address, code = code }
      count = count + 1
      address = address + size
    else
      address = address + 1
    end
  end
  return count
end

---------------------------------------------------------------------------------------
-- The keep entrance (a game bug)
---------------------------------------------------------------------------------------

---placeKeep puts three one-tile pieces in front of a keep: BT_KEEPDOOR_LEFT (71), _RIGHT (72)
---and the middle BT_KEEPDOOR (73). Each side piece has a picture for an entrance facing lower
---left and one for lower right, picked by map rotation + 2 for a keep turned 2 or 6. The
---middle one goes by map rotation alone, so on keeps turned 2 or 6 it is the wrong one - twice:
---its tile picture (updateBuildingGraphicsLayer) and the thin pillar picture UpdateKeepDoor
---draws over it every tick (anim_castle 0x1C/0x1E, manor house 0x20/0x22, with its offsets).
---Both choices get the keep's turn added here.
local function fixKeepDoor()
  local site = scan("66 3D 49 00 0F 85 ? ? ? ? 83 BE ? ? ? ? 00 74 ? 0F BF 8E ? ? ? ? 66 8B 14 8D "
    .. "? ? ? ? 66 03 96 ? ? ? ? 66 03 96 ? ? ? ? 66 83 EA 01 66 89 94 5F ? ? ? ? E9 ? ? ? ? "
    .. "8B 87 ? ? ? ? 83 F8 02 74 ? 83 F8 06 74", "the keep entrance picture")
  local sides = scan("0F B7 8E ? ? ? ? 66 83 F9 06 8B 87 ? ? ? ? 74 06 66 83 F9 02 75",
    "the keep entrance side pictures")
  local hook = site + 0x41
  local values = {
    MAP_ORI = core.readInteger(hook + 0x02), SHEET = core.readInteger(hook + 0x13),
    FIRST = core.readInteger(hook + 0x1B), STYLE = core.readInteger(hook + 0x22),
    SPRITE = core.readInteger(hook + 0x29), ORIENT = core.readInteger(sides + 3),
    GFX = core.readInteger(site + 0x38), DONE = site + 0x41 + core.readInteger(site + 0x3D),
  }
  if values.MAP_ORI ~= core.readInteger(sides + 0x0D) then
    error("the keep entrance pictures are not the code this module knows")
  end
  -- UpdateKeepDoor: `mov ecx, [map rotation] / cmp ecx, esi`, once for the manor house and
  -- once for the stone keep and stronghold
  local manor = scan("66 83 F9 28 75 66 8B 0D ? ? ? ? 3B CE C7 80 ? ? ? ? 33 05 00 00",
    "the manor entrance pillars") + 6
  local keep = scan("66 83 F9 29 74 06 66 83 F9 2A 75 61 8B 0D ? ? ? ? 3B CE C7 80 ? ? ? ? 2E 05 00 00",
    "the stone keep entrance pillars") + 12
  local rotation = core.readInteger(manor + 2)
  if core.readInteger(keep + 2) ~= rotation then
    error("the keep entrance pillars disagree on map rotation", 0)
  end
  local turned = assemble([[
mov ecx, [ROTATION]
push edx
movzx edx, word [eax + ORIENT]
cmp edx, 2
je kp_turn
cmp edx, 6
jne kp_done
kp_turn:
add ecx, 2
and ecx, 7
kp_done:
pop edx
ret
]], { ROTATION = rotation, ORIENT = values.ORIENT })
  local blob = assemble([[
movzx ecx, word [esi + ORIENT]
mov eax, [edi + MAP_ORI]
cmp ecx, 2
je kd_turn
cmp ecx, 6
jne kd_pick
kd_turn:
add eax, 2
kd_pick:
and eax, 7
xor edx, edx
cmp eax, 2
je kd_shaded
cmp eax, 6
jne kd_lit
kd_shaded:
mov edx, 1
kd_lit:
movsx eax, word [esi + SHEET]
mov cx, word [eax*4 + FIRST]
add cx, word [esi + STYLE]
add cx, word [esi + SPRITE]
add cx, dx
sub cx, 1
mov word [edi + ebx*2 + GFX], cx
jmp DONE
]], values)
  core.writeCode(hook, { 0xE9, core.itob(core.getRelativeAddress(hook, blob, -5)), 0x90 })
  for _, address in ipairs({ manor, keep }) do
    core.writeCode(address, { 0xE8, core.itob(core.getRelativeAddress(address, turned, -5)), 0x90 })
  end
end

---------------------------------------------------------------------------------------
-- Flags keep their spot when the map is turned (a game bug)
---------------------------------------------------------------------------------------

---A flag is an entity standing at a point inside its tile (eighths, +0x4C / +0x4E). Where that
---point is on screen depends on the map rotation (calculateEntityDrawOffset mirrors it), but the
---game works it out only when the flag is placed, so after turning the map the pole stands a few
---pixels off. Right after changeMapOrientation has set the new rotation, every flag gets it again.
local function fixFlagTurn()
  local turn = scan("56 8B F1 B9 ? ? ? ? E8 ? ? ? ? 8B 44 24 08 B9 ? ? ? ? A3 ? ? ? ? E8 ? ? ? ? 8B CE E8",
    "the map turning") + 0x20
  local offset = scan("8B 44 24 04 69 C0 E8 00 00 00 8D 14 08 0F B6 4A 4C 0F B6 42 4E 56 8B 35",
    "the entity draw offset")
  local entities = core.readInteger(scan(strips.AOB_ENTITY_PASS, "the map's entity drawing") + 3) - 0x1A
  local blob = assemble([[
pushad
mov ebx,1
ft_next:
cmp ebx,[ENTITIES+4]
jge ft_done
imul eax,ebx,0xE8
add eax,ENTITIES
cmp word [eax+0x3C],0
je ft_skip
movzx ecx,word [eax+0x1A]
cmp ecx,0x4C
je ft_flag
cmp ecx,0xBD
je ft_flag
cmp ecx,0xC9
jne ft_skip
ft_flag:
push ebx
mov ecx,ENTITIES
call OFFSET
ft_skip:
inc ebx
jmp ft_next
ft_done:
popad
mov ecx,esi
call REDRAW
jmp RESUME
]], { ENTITIES = entities, OFFSET = offset, REDRAW = turn + 7 + core.readInteger(turn + 3),
    RESUME = turn + 7 })
  core.writeCode(turn, { 0xE9, core.itob(core.getRelativeAddress(turn, blob, -5)), 0x90, 0x90 })
end

---Flags are put up in the middle of a tile (4/8, 4/8), so on a building's corner the pole stands
---half a tile in from the edge. Each tick a flag updates (UpdateFlag_1_2_4_Entity /
---UpdateFlag3Entity, both start with `mov eax, [current entity]`), its point inside the tile is moved
---to the edge of the building it stands on wherever its tile lies on that edge (0 or 7 eighths), and
---its draw offset is worked out again for the current map rotation.
local function flagsOnEdges(values)
  local offset = scan("8B 44 24 04 69 C0 E8 00 00 00 8D 14 08 0F B6 4A 4C 0F B6 42 4E 56 8B 35",
    "the entity draw offset")
  local entities = core.readInteger(scan(strips.AOB_ENTITY_PASS, "the map's entity drawing") + 3) - 0x1A
  local buildingLayer = startup.findBuildingLayer()
  local updates = {
    scan("A1 ? ? ? ? 69 C0 E8 00 00 00 0F BF 88 ? ? ? ? 0F BF 90 ? ? ? ? 56 0F BF B0", "the flag update"),
    scan("A1 ? ? ? ? 69 C0 E8 00 00 00 0F BF 88 ? ? ? ? 89 88 ? ? ? ? 0F B6 90 ? ? ? ? 83 E2 1F 3B 15",
      "the flag update (3)"),
  }
  local current = core.readInteger(updates[1] + 1)
  if current ~= core.readInteger(updates[2] + 1) then
    error("the flag updates are not the code this module knows")
  end
  local snap = assemble([[
pushad
mov esi,[CURRENT]
imul edi,esi,0xE8
add edi,ENTITIES
movzx eax,word [edi+0x4C]
shr eax,3
movzx edx,word [edi+0x4E]
shr edx,3
lea ecx,[edx+edx*2]
mov ecx,[ecx*4+TRANSLATE]
add ecx,eax
cmp ecx,MAX_TILES
jae fe_done
movsx ebx,word [BUILDING_LAYER+ecx*2]
test ebx,ebx
jle fe_done
cmp ebx,MAX_BUILDINGS
jae fe_done
imul ebx,ebx,BUILDING_SIZE
add ebx,BUILDINGS
mov ecx,4
movsx ebp,word [ebx+B_X]
cmp eax,ebp
jne fe_x_far
xor ecx,ecx
jmp fe_x_set
fe_x_far:
add ebp,[ebx+B_SIZE]
dec ebp
cmp eax,ebp
jne fe_x_set
mov ecx,7
fe_x_set:
shl eax,3
add eax,ecx
mov [edi+0x4C],ax
mov ecx,4
movsx ebp,word [ebx+B_Y]
cmp edx,ebp
jne fe_y_far
xor ecx,ecx
jmp fe_y_set
fe_y_far:
add ebp,[ebx+B_SIZE]
dec ebp
cmp edx,ebp
jne fe_y_set
mov ecx,7
fe_y_set:
shl edx,3
add edx,ecx
mov [edi+0x4E],dx
fe_done:
push esi
mov ecx,ENTITIES
call OFFSET
popad
mov eax,[CURRENT]
ret
]], { CURRENT = current, ENTITIES = entities, OFFSET = offset, TRANSLATE = values.TRANSLATE,
    MAX_TILES = 80400, BUILDING_LAYER = buildingLayer,
    MAX_BUILDINGS = MAX_BUILDINGS, BUILDING_SIZE = BUILDING_SIZE, BUILDINGS = values.BUILDINGS,
    B_X = B_X, B_Y = B_Y, B_SIZE = B_SIZE })
  for _, address in ipairs(updates) do
    core.writeCode(address, { 0xE8, core.itob(core.getRelativeAddress(address, snap, -5)) })
  end
end

---------------------------------------------------------------------------------------
-- Enable
---------------------------------------------------------------------------------------

-- where the module notes which pile of goods it is drawing (see strips.lua); for other modules
function startup.getGoodsMark()
  if not startup.goodsMark then startup.goodsMark = core.allocate(32, true) end
  return startup.goodsMark
end

-- Granary and armory goods drawn again over their building's later pieces, and the hovered building's health bar
-- held back to the end of the map (see strips.lua), so no overlay strip goes over them.
function startup.installOnTop(values, renderCore, stage, patches)
  local bar = scan(strips.AOB_BAR, "the building health bar") + strips.BAR_CALL_OFFSET
  local done = scan(strips.AOB_MAP_UNITS_DONE, "where the map is done with its units")
    + strips.MAP_UNITS_DONE_HOOK
  local g = {
    RENDER_CORE = renderCore,
    GOODS = core.allocate(strips.GOODS_SIZE * strips.GOODS_MAX, true), GOODS_COUNT = core.allocate(4, true),
    GOODS_MARK = startup.getGoodsMark(),
    BAR = core.allocate(16, true), BAR_ON = core.allocate(4, true),
    BAR_TARGET = readCallTarget(bar, 0, "the building health bar drawing"),
  }
  local barCall = assemble(strips.BAR_CALL_SCRIPT, { BAR = g.BAR, BAR_ON = g.BAR_ON })
  local after = values.FLAG_DRAW_HOOK
  if after == nil then
    local bytes = {}
    for offset = 0, strips.MAP_UNITS_DONE_SIZE - 1 do
      bytes[#bytes + 1] = string.format("0x%02X", core.readByte(done + offset) & 0xFF)
    end
    after = assemble(strips.END_TRAMPOLINE_SCRIPT:gsub("ORIGINAL", "db " .. table.concat(bytes, ",")),
      { RESUME = done + strips.MAP_UNITS_DONE_SIZE })
  end
  g.NEXT = after
  local endDraw = assemble(strips.END_DRAW_SCRIPT, g)
  local jump = { 0xE9, core.itob(core.getRelativeAddress(done, endDraw, -5)), 0x90, 0x90, 0x90, 0x90, 0x90 }
  local replaced = false
  for _, patch in ipairs(patches) do
    if patch.address == done then
      patch.code, replaced = jump, true
    end
  end
  if not replaced then stage(done, jump) end
  stage(bar + 1, { core.itob(core.getRelativeAddress(bar, barCall, -5)) })
  values.GOODS, values.GOODS_COUNT = g.GOODS, g.GOODS_COUNT
  values.GOODS_MARK = g.GOODS_MARK
  values.GOODS_PIECE = assemble(strips.GOODS_PIECE_SCRIPT, values)
end

function startup.installDrawing(config)
  local patches = {}
  local function stage(address, code)
    patches[#patches + 1] = { address = address, code = code }
  end

  local tail = scan(AOB_TAIL, "the end of the building overlay drawing")
  local pixelFormat = core.readInteger(scan(AOB_PIXEL_FORMAT, "the pixel format")
    + PIXEL_FORMAT_OPERAND)
  local orientation = core.readInteger(scan(AOB_MAP_ORIENTATION, "the map orientation")
    + MAP_ORIENTATION_OPERAND)
  local unitsTest = scan(AOB_UNITS_ON_BUILDING, "the units-on-building test")
  local typeDisplacement = core.readInteger(tail + TYPE_DISPLACEMENT_OPERAND)
  local renderCore = core.readInteger(tail + CORE_OPERAND)
  local selected = readOperand(tail, TAIL_SELECTED, "the selected building")
  local renderGm = unwrapCall(tail + RENDER_GM_REL_OPERAND + 4 + core.readInteger(tail + RENDER_GM_REL_OPERAND))
  if (core.readByte(tail - 10) & 0xFF) ~= 0xB9 or (core.readByte(tail - 5) & 0xFF) ~= 0xE8
      or (core.readByte(renderGm + RENDER_GM_BLIT_CALL) & 0xFF) ~= 0xE8 then
    error("the game's overlay drawing is not the one this module knows")
  end
  local blit = renderGm + RENDER_GM_BLIT_CALL + 5
    + core.readInteger(renderGm + RENDER_GM_BLIT_CALL + 1)
  local buildings = (typeDisplacement - B_TYPE) & 0xFFFFFFFF
  local roofDefaults
  if setting(config, "mouse", "hover_only") then
    local ok, result = pcall(startup.resolveRoofDefaults, buildings)
    if ok then
      roofDefaults = result
    else
      log(ERROR, "Tower roof adjustment is off: " .. tostring(result))
    end
  end

  local drawing = {
    block = core.allocate(16, true),           -- +0 overlay count, +4 tool on, +8 picked record
    records = core.allocate(MAX_OVERLAYS * RECORD_SIZE, true),
  }

  local original = {}
  for offset = 0, TAIL_SIZE - 1 do
    original[#original + 1] = string.format("0x%02X", core.readByte(tail + offset) & 0xFF)
  end
  local values = {
    BUILDINGS = buildings, BSHOWN = B_SHOWN, STATE = drawing.block, SELECTED = selected,
    FRAME0 = B_FRAMES[1], FRAME1 = B_FRAMES[2], FRAME2 = B_FRAMES[3], FRAME3 = B_FRAMES[4],
    BTYPE = B_TYPE, OCCUPIED = B_OCCUPIED, VARIATION = B_VARIATION, VARIATION_X = VARIATION_X,
    GATE_STATE = B_GATE_STATE, SCRATCH = core.allocate(32, true), MAP_ORIENTATION = orientation,
    PIXEL_FORMAT = pixelFormat, RECORDS = drawing.records, RECORD_SIZE = RECORD_SIZE,
    RENDER_CORE = renderCore, BLIT = blit, RESUME = tail + TAIL_SIZE,
    HOVER_ONLY = roofDefaults and 1 or 0, ROOF_DEFAULTS = roofDefaults,
    LAST_HOVER = core.allocate(4, true), VIEWPORT = core.allocate(4, true),
    GATED = core.allocate(4, true), MOUSE_X = 0, MOUSE_Y = 0,
    V_VIEW = core.readInteger(scan(AOB_V_VIEW, "the V view flag") + V_VIEW_OBJECT) + V_VIEW_FIELD,
    VP_HOVER = VP_HOVER, VP_MOUSE_X = VP_MOUSE_X, VP_MOUSE_Y = VP_MOUSE_Y,
    ZOOMED_OUT = renderCore + 0x54,
    TRANSLATE = readOperand(unitsTest, UNITS_TRANSLATE, "the tile rows"),
    UNIT_TILES = readOperand(unitsTest, UNITS_TILES, "the units on the tiles"),
    UNIT_OWNER = readOperand(unitsTest, UNITS_OWNER, "the unit owner"),
    PLAYER_IDS = readOperand(unitsTest, UNITS_PLAYERS, "the players"),
    UNIT_SIZE = UNIT_SIZE, LORD = LORD, KEEP_FIRST = KEEP_FIRST, KEEP_LAST = KEEP_LAST, B_X = B_X, B_Y = B_Y, B_SIZE = B_SIZE, B_UID = B_UID,
    BUILDING_SIZE = BUILDING_SIZE,
    R_TYPE = R_TYPE, R_UNITS = R_UNITS, R_ENTRANCE = R_ENTRANCE, R_GATE = R_GATE, R_X = R_X,
    R_Y = R_Y, R_W = R_W, R_H = R_H, R_DATA565 = R_DATA565, R_DATA555 = R_DATA555,
    R_OUT565 = R_OUT565, R_OUT555 = R_OUT555, R_NAME = R_NAME,
  }
  local unitBase = values.UNIT_OWNER - U_OWNER
  values.UNIT_TYPE, values.UNIT_NEXT = unitBase + U_TYPE, unitBase + U_NEXT
  values.UNIT_PASSAGE = unitBase + U_PASSAGE
  local script = SCRIPT:gsub("%f[%w_]ORIGINAL%f[^%w_]", "db " .. table.concat(original, ","))
  values.UNITS_HERE = assemble(UNITS_SCRIPT, values)
  values.FRAME = core.allocate(4, true)
  -- the frame a building last had a roof drawn (this module's "empty" overlays, tower roofs)
  values.MAX_BUILDINGS = MAX_BUILDINGS
  values.ROOF_SHOWN = core.allocate(MAX_BUILDINGS * 4, true)
  values.HIDE_UNITS = setting(config, "drawing", "hide_units") and 1 or 0
  values.COVER_UNITS = setting(config, "drawing", "cover_units") and 1 or 0
  local start = scan(AOB_FRAME_START, "the start of the map drawing")
  values.MOUSE_X = core.readInteger(start + FRAME_START_MOUSE_X)
  values.MOUSE_Y = core.readInteger(start + FRAME_START_MOUSE_Y)
  values.FRAME_RESUME = start + FRAME_START_HOOK + FRAME_START_SIZE
  local frameHook = assemble(strips.FRAME_START_SCRIPT, values)
  stage(start + FRAME_START_HOOK,
    { 0xE9, core.itob(core.getRelativeAddress(start + FRAME_START_HOOK, frameHook, -5)), 0x90 })
  if values.HOVER_ONLY == 1 then
    values.HOVERED = assemble(strips.HOVER_SCRIPT, values)
  else
    values.HOVERED = 0
  end
  values.TILE_STRIPS = 0
  values.REMEMBER = 0
  values.CALL_COUNT, values.CALLS_DRAW = core.allocate(4, true), 0
  values.GOODS, values.GOODS_COUNT, values.GOODS_PIECE = 0, 0, 0
  values.GOODS_MARK, values.SHIELDS_GM = startup.getGoodsMark(), strips.SHIELDS_GM
  values.GRANARY, values.ARMORY = strips.GRANARY, strips.ARMORY
  values.GOODS_GM, values.GOODS_SIZE, values.GOODS_MAX = strips.GOODS_GM, strips.GOODS_SIZE, strips.GOODS_MAX
  values.FLAGS_ON_TOP = setting(config, "drawing", "flags_on_top") and 1 or 0
  if setting(config, "drawing", "tile_by_tile") then
    local beforeLayering = #patches
    local ok, problem = pcall(function()
      local piece = scan(strips.AOB_TILE_PIECE, "where the map draws a building piece")
      values.TILE_X = core.readInteger(piece + strips.TILE_X_OPERAND)
      values.TILE_RESUME = piece + strips.TILE_HOOK + strips.TILE_HOOK_SIZE
      values.CAM = core.allocate(8, true)
      values.SX, values.SY = core.allocate(4, true), core.allocate(4, true)
      values.OLD = core.allocate(4, true)
      values.PENDING = core.allocate(MAX_BUILDINGS * strips.SLOT_SIZE, true)
      values.MAX_BUILDINGS, values.SLOT_SIZE, values.ENTRY_SIZE = MAX_BUILDINGS, strips.SLOT_SIZE, strips.ENTRY_SIZE
      values.ENTRIES_SIZE, values.MAX_ENTRIES = strips.ENTRIES_SIZE, strips.MAX_ENTRIES
      values.R_STRIPS, values.R_STRIP_COUNT, values.R_PHASE = strips.R_STRIPS, strips.R_STRIP_COUNT, strips.R_PHASE
      local faded = renderGm + RENDER_GM_BLEND
      values.TGX_FADED = readCallTarget(faded, 0xC9, "the faded picture drawing")
      values.INDEXED = readCallTarget(faded, 0x96, "the colour-indexed picture drawing")
      values.INDEXED_FADED = readCallTarget(faded, 0xF7, "the faded colour-indexed picture drawing")
      local f1 = scan(F1_AOB, "the building overlay drawing")
      values.OWNER_GLOBAL = readOperand(f1, { 0x33, { 0xA3 } }, "the drawn owner colour")
      values.SPRITE_GLOBAL = readOperand(f1, { 0xFF, { 0xC7, 0x05 } }, "the drawn sprite")
      values.DRAW_KIND, values.DRAW_ALPHA = core.allocate(4, true), core.allocate(4, true)
      values.KEY = core.allocate(4, true)
      values.DRAW_OWNER, values.DRAW_SPRITE = core.allocate(4, true), core.allocate(4, true)
      values.CAMERA = assemble(strips.CAMERA_SCRIPT, values)
      values.LOG_MAX, values.LOG_ENTRY = strips.LOG_MAX, strips.LOG_ENTRY
      values.LOG = core.allocate(strips.LOG_MAX * strips.LOG_ENTRY, true)
      values.LOG_COUNT, values.LOG_FRAME = core.allocate(4, true), core.allocate(4, true)
      values.LOG_B, values.LOG_OFF = core.allocate(4, true), core.allocate(4, true)
      core.writeInteger(values.LOG_OFF, 1)
      values.BLIT_ONE = assemble(strips.BLIT_ONE_SCRIPT, values)
      values.DRAW_STRIP = assemble(strips.DRAW_STRIP_SCRIPT, values)
      values.REMEMBER_AT = assemble(strips.REMEMBER_AT_SCRIPT, values)
      values.REMEMBER = assemble(strips.REMEMBER_SCRIPT, values)
      values.MARK_UNITS = 0
      local beforeSorting = #patches
      local sortOk, sortProblem = pcall(function()
        if values.COVER_UNITS == 0 and values.HIDE_UNITS == 0 and values.FLAGS_ON_TOP == 0 then
          values.MARKED, values.MARK_B = 0, 0
          return
        end
        local queue = scan("83 C0 FF 83 F8 04 0F 87 ? ? ? ? 56 FF 24 85", "where the map queues a unit")
        local note = scan("83 7C 24 18 FF 75 ? 8B 54 24 14 85 D2 7D", "where the map draws a unit")
        local done = scan("8B 44 24 2C 83 C0 01 3B 44 24 20 89 44 24 2C 0F 8C ? ? ? ? 5F 5E 5D 5B 83 C4 24",
          "where the map is done with a unit")
        local u = {}
        for key, value in pairs(values) do u[key] = value end
        u.MAX_UNITS = strips.MAX_UNITS
        u.UNIT_STAMP = core.allocate(strips.MAX_UNITS * 4, true)
        u.UNIT_BUILDING = core.allocate(strips.MAX_UNITS * 4, true)
        u.MARK_B = core.allocate(4, true)
        u.MARK_SCRATCH = core.allocate(8, true)
        for _, name in ipairs({ "UX", "UX2", "UY", "UY2", "ZJ_END", "N_B", "Q_FROM", "ACTIVE", "COVER_HIT",
          "COVER_DRAW", "RX0", "RX1", "RY0", "RY1", "DY0", "DY1" }) do
          u[name] = core.allocate(4, true)
        end
        u.CLIP_TOP, u.CLIP_BOTTOM = values.RENDER_CORE + 0x58, values.RENDER_CORE + 0x5C
        u.BUCKET = core.readInteger(queue - 0x1F)
        u.BUCKET_COUNTS = core.readInteger(queue + 0x16)
        u.BUCKET_ROOM = 512
        u.QUEUED_AT = core.allocate(5 * 512 * 4, true)
        u.QUEUE_RESUME = queue + 6
        u.GM_LIMIT = 0x100
        u.FIRST_FRAMES = core.readInteger(renderGm + RENDER_GM_FIRST_FRAMES)
        u.WIDTHS = core.readInteger(renderGm + RENDER_GM_WIDTHS)
        u.MAX_SIDE = strips.MAX_SIDE
        u.PITCH, u.SURFACE_W, u.SURFACE_H = strips.PITCH, strips.PITCH // 2, strips.SURFACE_H
        u.SURFACE_PTR = core.readInteger(values.BLIT + 0x50)
        u.SNAP = core.allocate((strips.MAX_SIDE + 32) * strips.MAX_SIDE * 2, true)
        u.AFTER = core.allocate((strips.MAX_SIDE + 32) * strips.MAX_SIDE * 2, true)
        u.UNIT_PATH = note + 7 + core.readByte(note + 6)
        u.PICTURE_PATH = note + 7
        u.REDRAW_RESUME = done + 7
        u.UNIT_SKIP = done
        u.CALL_SIZE, u.CALL_MAX = strips.CALL_SIZE, strips.CALL_MAX
        u.CALLS = core.allocate(strips.CALL_SIZE * strips.CALL_MAX, true)
        u.CALL_COUNT = values.CALL_COUNT
        u.HIDE_BACK = setting(config, "drawing", "back_flag_behind") and 1 or 0
        u.MAX_TILES = 80400
        local mapUnitsDone = 0
        if values.FLAGS_ON_TOP == 1 then
          mapUnitsDone = scan(strips.AOB_MAP_UNITS_DONE, "where the map is done with its units")
            + strips.MAP_UNITS_DONE_HOOK
          if core.readInteger(note + 0x1C) ~= values.RENDER_CORE then
            error("the map's picture drawing is not the code this module knows")
          end
          u.PIC_ALPHA = readCallTarget(note, 0x20, "the map's alpha picture drawing")
          u.PIC_BLEND = readCallTarget(note, 0x36, "the map's faded picture drawing")
          u.PIC_PLAIN = readCallTarget(note, 0x49, "the map's picture drawing")
          u.FLAG_RESUME = mapUnitsDone + strips.MAP_UNITS_DONE_SIZE
          u.CALLS_DRAW = assemble(strips.CALLS_DRAW_SCRIPT, u)
          values.CALLS_DRAW = u.CALLS_DRAW
        end
        u.COVER = assemble(strips.COVER_SCRIPT, u)
        u.KEEP = assemble(strips.KEEP_SCRIPT, u)
        local queueHook = assemble(strips.QUEUE_SCRIPT, u)
        local noteHook = assemble(strips.NOTE_SCRIPT, u)
        local redrawHook = assemble(strips.REDRAW_SCRIPT, u)
        values.MARK_UNITS = assemble(strips.MARK_SCRIPT, u)
        values.MARKED = core.allocate(MAX_BUILDINGS * 4, true)
        values.MARK_B = u.MARK_B
        stage(queue, { 0xE9, core.itob(core.getRelativeAddress(queue, queueHook, -5)), 0x90 })
        stage(note, { 0xE9, core.itob(core.getRelativeAddress(note, noteHook, -5)), 0x90, 0x90 })
        stage(done, { 0xE9, core.itob(core.getRelativeAddress(done, redrawHook, -5)), 0x90, 0x90 })
        if mapUnitsDone ~= 0 then
          local bytes = {}
          for offset = 0, strips.MAP_UNITS_DONE_SIZE - 1 do
            bytes[#bytes + 1] = string.format("0x%02X", core.readByte(mapUnitsDone + offset) & 0xFF)
          end
          local flagDraw = assemble(strips.FLAG_DRAW_SCRIPT:gsub("ORIGINAL", "db " .. table.concat(bytes, ",")), u)
          stage(mapUnitsDone, { 0xE9, core.itob(core.getRelativeAddress(mapUnitsDone, flagDraw, -5)),
            0x90, 0x90, 0x90, 0x90, 0x90 })
          values.FLAG_DRAW_HOOK = flagDraw
          -- the entity pass: its picture calls go through a stub that holds flags back
          local layerOk, buildingLayer, entitySpan = pcall(function()
            -- the entity slot search: the slots' count (+12: 3000, 6000 in Extreme)
            local slots = scan("53 55 8B D9 56 8B 73 08 33 ED 81 FE ? ? ? ? 7D 2F 8B C6 69 C0 E8 00 00 00 "
              .. "8D 44 18 3C 8B FF 66 39 28 74 1C 81 FE ? ? ? ? 0F 8D BF 00 00 00", "the entity slots")
            return startup.findBuildingLayer(), core.readInteger(slots + 12) * 0xE8
          end)
          if not layerOk then
            log(ERROR, "Keep flag draw ordering for overlays is off: " .. tostring(buildingLayer))
          else
            local pass = scan(strips.AOB_ENTITY_PASS, "the map's entity drawing")
            local routines = { [u.PIC_ALPHA] = 7, [u.PIC_BLEND] = 5, [u.PIC_PLAIN] = 4 }
            local hooked = 0
            local address = pass
            while address < pass + strips.ENTITY_PASS_SIZE do
              if (core.readByte(address) & 0xFF) == 0xE8 then
                local target = (address + 5 + core.readInteger(address + 1)) & 0xFFFFFFFF
                local args = routines[unwrapCall(target)]
                if args ~= nil then
                  local stub = assemble(strips.ENTITY_CALL_SCRIPT, { TARGET = target, ARGS = args,
                    CALLS = u.CALLS, CALL_COUNT = u.CALL_COUNT, CALL_SIZE = u.CALL_SIZE, CALL_MAX = u.CALL_MAX,
                    SPRITE_GLOBAL = u.SPRITE_GLOBAL, OWNER_GLOBAL = u.OWNER_GLOBAL, HIDE_BACK = u.HIDE_BACK,
                    MAX_TILES = u.MAX_TILES, BUILDING_LAYER = buildingLayer, MAX_BUILDINGS = MAX_BUILDINGS,
                    FRAME = values.FRAME, MARKED = values.MARKED, ENTITIES = core.readInteger(pass + 3) - 0x1A,
                    ENTITY_SPAN = entitySpan, BUILDING_SIZE = BUILDING_SIZE, BUILDINGS = values.BUILDINGS,
                    B_X = B_X, B_Y = B_Y, B_SIZE = B_SIZE, MAP_ROTATION = values.MAP_ORIENTATION })
                  stage(address + 1, { bytesOf(stub - (address + 5)) })
                  hooked = hooked + 1
                  address = address + 4
                end
              end
              address = address + 1
            end
            if hooked == 0 then
              log(ERROR, "Keep flag draw ordering for overlays is off.")
              log(WARNING, "flags on keeps may still show behind overlays (entity drawing not found)")
            end
          end
        end
        core.writeInteger(values.LOG_OFF, values.COVER_UNITS == 1 and 0 or 1)
      end)
      if not sortOk then
        for index = #patches, beforeSorting + 1, -1 do patches[index] = nil end
        values.CALLS_DRAW, values.MARK_UNITS, values.FLAG_DRAW_HOOK = 0, 0, nil
        values.MARKED, values.MARK_B = 0, 0
        log(ERROR, "Unit draw ordering for overlays is off.")
        log(WARNING, "units on buildings may show over overlays: " .. tostring(sortProblem))
      end
      local beforeOnTop = #patches
      local onTopOk, onTopProblem = pcall(startup.installOnTop, values, renderCore, stage, patches)
      if not onTopOk then
        for index = #patches, beforeOnTop + 1, -1 do patches[index] = nil end
        values.GOODS, values.GOODS_PIECE = 0, 0
        log(ERROR, "Drawing granary and armory goods and the health bar over overlays is off: " .. tostring(onTopProblem))
      end
      local tileHook = assemble(strips.TILE_SCRIPT, values)
      stage(piece + strips.TILE_HOOK,
        { 0xE9, core.itob(core.getRelativeAddress(piece + strips.TILE_HOOK, tileHook, -5)) })
      values.TILE_STRIPS = 1
    end)
    if not ok then
      for index = #patches, beforeLayering + 1, -1 do patches[index] = nil end
      values.TILE_STRIPS, values.REMEMBER, values.CALLS_DRAW = 0, 0, 0
      log(ERROR, "Layered building overlays are off. Overlays will draw in one piece.")
      log(WARNING, "overlays are drawn in one piece: " .. tostring(problem))
    end
  end
  local blob = assemble(script, values)
  local entry = blob
  stage(tail, { 0xE9, core.itob(core.getRelativeAddress(tail, entry, -5)), 0x90, 0x90 })
  commitPatches(patches)
  state, overlays = drawing, {}
  return tail, renderGm, values
end

function startup.startDrawing(config)
  if startup.drawingFailed then return end
  local ok, tail, renderGm, values = pcall(startup.installDrawing, config)
  if not ok then
    startup.drawingFailed = true
    log(ERROR, "Building overlay drawing is off: " .. tostring(tail))
    return
  end


  local sitesOk, sitesProblem = pcall(installSites, tail, renderGm, values, prepareVanillaOverlays)
  if not sitesOk then
    local feature = values.HOVER_ONLY == 1 and "Moving game overlays and adjusting tower roofs"
      or "Moving the game's building overlays"
    log(ERROR, feature .. " is off: " .. tostring(sitesProblem))
    values.SITES, values.SITE_COUNT, values.SITE_STRIDE = state.records, 0, TYPE_COUNT * RECORD_SIZE
    values.PANEL_FRAME = values.PANEL_FRAME or core.allocate(4, true)
  end

  if setting(config, "editor", "enabled") then
    local ok, message = pcall(installPanel, values)
    if not ok then
      log(ERROR, "The building panel overlay tool is off: " .. tostring(message))
    end
  end

  if setting(config, "flags", "on_edges") then
    local ok, message = pcall(flagsOnEdges, values)
    if not ok then
      log(ERROR, "Flag placement at tile edges is off.")
      log(WARNING, "flags stay in the middle of their tiles: " .. tostring(message))
    end
  end

  for _, source in ipairs(pending) do
    startup.registerSource(source.folder, source.entries)
  end
  pending = {}
  log(INFO, string.format("%d overlay(s) active", #overlays))

  -- Saved spots live in the user data folder, which opens at afterInit. Sources apply in load
  -- order, so the last one wins for a game picture as with the packaged lists.
  hooks.registerHookCallback("afterInit", function()
    calibrationReady = true
    applyCalibration(nil)
    for _, source in ipairs(loadedSources) do
      applyCalibration(source)
    end
  end)
end

function startup.discoverSources()
  -- Every active plugin with resources/modsupport/building-overlays/overlays.lua is read without
  -- the plugin having to call in (a plugin re-exported by a tool loses its init.lua).
  local ok, problem = pcall(function()
    for _, extension in pairs(allActiveExtensions or {}) do
      if extension.name ~= nil and extension:type() == "PluginLoader" then
        local path = "ucp/plugins/" .. extension.name .. "-*/resources/modsupport/building-overlays/"
        local file = io.open(path .. "overlays.lua", "rb")
        if file ~= nil then
          file:close()
          local folder, entries = startup.readSource(path)
          if entries ~= nil then
            pending[#pending + 1] = { folder = folder, entries = entries }
          end
        end
      end
    end
  end)
  if not ok then
    log(WARNING, "could not look through the plugins: " .. tostring(problem))
  end
end

function startup.enable(self, config)
  if config ~= nil and type(config) ~= "table" then
    log(ERROR, "Building Overlays: invalid settings type. Using defaults.")
    state = false
    return
  end
  config = validateSettings(config or {})
  startup.discoverSources()
  if setting(config, "flags", "follow_turn") then
    local ok, message = pcall(fixFlagTurn)
    if not ok then
      log(ERROR, "Flag repositioning when the map turns is off: " .. tostring(message))
    end
  end
  if setting(config, "keep_entrance", "enabled") then
    local ok, message = pcall(fixKeepDoor)
    if not ok then
      log(ERROR, "The keep entrance drawing fix is off: " .. tostring(message))
    end
  end

  for group, settings in pairs(DEFAULTS) do
    for name in pairs(settings) do
      if group ~= "keep_entrance" and (group ~= "flags" or name ~= "follow_turn")
          and setting(config, group, name) == true then
        return startup.startDrawing(config)
      end
    end
  end
  if #pending > 0 then return startup.startDrawing(config) end
  state = false
end

function startup.registerOverlaySource(self, path)
  local folder, entries = startup.readSource(path)
  if not entries then return end
  if state then
    startup.registerSource(folder, entries)
  elseif not startup.drawingFailed then
    pending[#pending + 1] = { folder = folder, entries = entries }
    if state == false then startup.startDrawing({}) end
  end
end

-- Plugins only see what is listed as public.
return {
  enable = startup.enable,
  disable = function(self, config) end,
  registerOverlaySource = startup.registerOverlaySource,
  getGoodsMark = function(self) return startup.getGoodsMark() end,
  -- for a module that put `wrapper` in place of game calls to `routine`
  registerCallWrapper = function(self, wrapper, routine)
    wrappedCalls[wrapper & 0xFFFFFFFF] = routine & 0xFFFFFFFF
  end,
}, {
  public = { "registerOverlaySource", "getGoodsMark" },
}
