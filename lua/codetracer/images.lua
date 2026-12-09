--- Terminal & nested panel graphics (§E7, E0 row 4c).
---
--- Supports `image.nvim` when installed and enabled, plus built-in multi-backend
--- terminal graphics (`sixel` raw unwrapped for tmux 3.8, `kitty` chunked APC,
--- `iterm2` OSC 1337, and `octant` 24-bit TrueColor extmark virtual lines),
--- window-clipped placement, and nested inline graphics anchored inside regular
--- CodeTracer panels.
local state = require("codetracer.state")

local M = {}

local ESC = "\27"
local BEL = "\7"

M.PANE = "frameViewer"
M.BACKENDS = { "sixel", "kitty", "iterm2", "octant" }
M.nested_ns = vim.api.nvim_create_namespace("codetracer.nested_graphics")
M.pane_ns = vim.api.nvim_create_namespace("codetracer.pane_graphics")

-- Active terminal placements indexed by buffer -> id -> record, so WinClosed,
-- BufHidden, WinScrolled, WinResized, and VimLeavePre can clean up reliably.
M._placements = {}
M._next_kitty_id = 4000
M._writer = nil
M._render_cache = {}
M._attached = false
M._hl_cache = {}

-- ---------------------------------------------------------------------------
-- Pure Lua helpers: PNG dimensions, minimal PNG encoder, viewport clipping
-- ---------------------------------------------------------------------------

local function u32be(n)
  local b1 = bit.band(bit.rshift(n, 24), 0xff)
  local b2 = bit.band(bit.rshift(n, 16), 0xff)
  local b3 = bit.band(bit.rshift(n, 8), 0xff)
  local b4 = bit.band(n, 0xff)
  return string.char(b1, b2, b3, b4)
end

local function read_u32be(s, offset)
  local b1, b2, b3, b4 = s:byte(offset, offset + 3)
  if not b4 then
    return nil
  end
  return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

local crc_table = nil
local function crc32(str)
  if crc_table == nil then
    crc_table = {}
    for i = 0, 255 do
      local c = i
      for _ = 1, 8 do
        if bit.band(c, 1) ~= 0 then
          c = bit.bxor(0xedb88320, bit.rshift(c, 1))
        else
          c = bit.rshift(c, 1)
        end
      end
      crc_table[i] = c
    end
  end
  local c = 0xffffffff
  for i = 1, #str do
    local idx = bit.band(bit.bxor(c, str:byte(i)), 0xff)
    c = bit.bxor(crc_table[idx], bit.rshift(c, 8))
  end
  return bit.band(bit.bxor(c, 0xffffffff), 0xffffffff)
end

local function adler32(str)
  local a, b = 1, 0
  for i = 1, #str do
    a = (a + str:byte(i)) % 65521
    b = (b + a) % 65521
  end
  return b * 65536 + a
end

local function png_chunk(kind, data)
  local body = kind .. data
  return u32be(#data) .. body .. u32be(crc32(body))
end

--- Parse width and height from PNG bytes (IHDR chunk).
function M.parse_png_dimensions(png_bytes)
  if type(png_bytes) ~= "string" or #png_bytes < 24 then
    return nil, nil
  end
  if png_bytes:sub(1, 8) ~= "\137PNG\r\n\26\n" then
    return nil, nil
  end
  if png_bytes:sub(13, 16) ~= "IHDR" then
    return nil, nil
  end
  return read_u32be(png_bytes, 17), read_u32be(png_bytes, 21)
end

--- Encode an RGB pixel grid `{ width, height, pixels }` into valid PNG bytes
--- using uncompressed zlib blocks (zero external dependencies).
--- `pixels` is a flat 1-based array of `r, g, b` bytes (length `w * h * 3`).
function M.encode_png(grid)
  local w = math.max(1, math.floor(grid.width or 1))
  local h = math.max(1, math.floor(grid.height or 1))
  local pixels = grid.pixels or {}
  local raw_rows = {}
  for y = 0, h - 1 do
    local row = { "\0" }
    local base = y * w * 3
    for x = 0, w - 1 do
      local i = base + x * 3
      row[#row + 1] = string.char(pixels[i + 1] or 0, pixels[i + 2] or 0, pixels[i + 3] or 0)
    end
    raw_rows[#raw_rows + 1] = table.concat(row)
  end
  local raw = table.concat(raw_rows)

  -- Wrap raw scanlines in uncompressed zlib stored blocks (max 65535 bytes/block).
  local zparts = { "\120\1" }
  local pos = 1
  local total = #raw
  while pos <= total do
    local chunk_len = math.min(65535, total - pos + 1)
    local last = (pos + chunk_len - 1 >= total) and 1 or 0
    local nlen = bit.bxor(chunk_len, 0xffff)
    zparts[#zparts + 1] = string.char(
      last,
      bit.band(chunk_len, 0xff),
      bit.band(bit.rshift(chunk_len, 8), 0xff),
      bit.band(nlen, 0xff),
      bit.band(bit.rshift(nlen, 8), 0xff)
    )
    zparts[#zparts + 1] = raw:sub(pos, pos + chunk_len - 1)
    pos = pos + chunk_len
  end
  zparts[#zparts + 1] = u32be(adler32(raw))

  local ihdr = u32be(w) .. u32be(h) .. "\8\2\0\0\0"
  return "\137PNG\r\n\26\n"
    .. png_chunk("IHDR", ihdr)
    .. png_chunk("IDAT", table.concat(zparts))
    .. png_chunk("IEND", "")
end

--- Compute clamped scroll offset, percentage, and scrollbar geometry.
function M.clip_viewport(total_h, view_h, scroll_px, bar_rows)
  total_h = math.max(1, math.floor(total_h or 1))
  view_h = math.max(1, math.floor(view_h or 1))
  local max_scroll = math.max(0, total_h - view_h)
  local clamped = math.max(0, math.min(max_scroll, math.floor(scroll_px or 0)))
  local pct = max_scroll <= 0 and 100 or math.floor((clamped * 100 / max_scroll) + 0.5)
  local rows = math.max(1, math.floor(bar_rows or 10))
  local thumb_len = total_h <= view_h and rows
    or math.max(1, math.min(rows, math.floor((rows * view_h / total_h) + 0.5)))
  local max_top = math.max(0, rows - thumb_len)
  local thumb_top = max_scroll <= 0 and 0 or math.floor((max_top * clamped / max_scroll) + 0.5)
  return {
    scroll_px = clamped,
    max_scroll_px = max_scroll,
    view_h = math.min(view_h, total_h),
    total_h = total_h,
    pct = pct,
    thumb_top = thumb_top,
    thumb_len = thumb_len,
  }
end

--- Crop and nearest-neighbor resize an in-memory RGB pixel grid.
function M.crop_and_scale_grid(grid, scroll_px, view_h, out_w, out_h)
  local sw = math.max(1, grid.width)
  local sh = math.max(1, grid.height)
  local clip = M.clip_viewport(sh, view_h or sh, scroll_px or 0)
  local sy0 = clip.scroll_px
  local crop_h = math.max(1, math.min(clip.view_h, sh - sy0))
  out_w = math.max(1, math.floor(out_w or sw))
  out_h = math.max(1, math.floor(out_h or crop_h))
  local src = grid.pixels
  local dst = {}
  local k = 1
  for y = 0, out_h - 1 do
    local sy = sy0 + math.min(crop_h - 1, math.floor(y * crop_h / out_h))
    local row_base = sy * sw * 3
    for x = 0, out_w - 1 do
      local sx = math.min(sw - 1, math.floor(x * sw / out_w))
      local idx = row_base + sx * 3
      dst[k] = src[idx + 1] or 0
      dst[k + 1] = src[idx + 2] or 0
      dst[k + 2] = src[idx + 3] or 0
      k = k + 3
    end
  end
  return { width = out_w, height = out_h, pixels = dst }, clip
end

--- Generate a crisp built-in synthetic tall visual fixture (used when no
--- external renderer is available and in headless tests).
function M.synthetic_grid(view, width, height, theme)
  width = math.max(16, math.floor(width or 160))
  height = math.max(16, math.floor(height or 480))
  local light = theme == "light"
  local bg = light and { 246, 248, 251 } or { 18, 22, 30 }
  local card = light and { 255, 255, 255 } or { 28, 34, 46 }
  local border = light and { 205, 214, 226 } or { 54, 66, 86 }
  local accent1 = view == "visualizer" and { 99, 179, 237 }
    or (view == "eventlog" and { 104, 211, 145 } or { 129, 140, 248 })
  local accent2 = view == "visualizer" and { 246, 173, 85 }
    or (view == "eventlog" and { 245, 101, 101 } or { 56, 189, 248 })
  local pixels = {}
  local k = 1
  for y = 0, height - 1 do
    local band = math.floor(y / 60)
    local by = y % 60
    for x = 0, width - 1 do
      local r, g, b = bg[1], bg[2], bg[3]
      if y < 24 then
        -- Top header gradient bar
        local t = x / math.max(1, width - 1)
        r = math.floor(accent1[1] * (1 - t) + accent2[1] * t)
        g = math.floor(accent1[2] * (1 - t) + accent2[2] * t)
        b = math.floor(accent1[3] * (1 - t) + accent2[3] * t)
      elseif x >= 8 and x < width - 8 and by >= 8 and by < 52 then
        -- Card surface with left accent stripe and deterministic bar chart
        if x < 12 then
          local c = (band % 2 == 0) and accent1 or accent2
          r, g, b = c[1], c[2], c[3]
        elseif by == 8 or by == 51 or x == width - 9 then
          r, g, b = border[1], border[2], border[3]
        else
          local bar_w = math.floor(((band * 37 + 29) % 70 + 20) * (width - 32) / 100)
          if by >= 22 and by <= 34 and x >= 20 and x < 20 + bar_w then
            local c = ((band + math.floor(x / 24)) % 2 == 0) and accent1 or accent2
            r, g, b = c[1], c[2], c[3]
          else
            r, g, b = card[1], card[2], card[3]
          end
        end
      end
      pixels[k] = r
      pixels[k + 1] = g
      pixels[k + 2] = b
      k = k + 3
    end
  end
  return { width = width, height = height, pixels = pixels }
end

-- ---------------------------------------------------------------------------
-- Pure Lua Protocol Encoders: Sixel, Kitty, iTerm2, Octant/Half-Block
-- ---------------------------------------------------------------------------

local function quantize_6(v)
  return math.floor((v * 5 + 127) / 255)
end

local function sxl_rle(run_ch, run_len, out)
  if run_len <= 0 then
    return
  end
  if run_len >= 4 then
    out[#out + 1] = ("!%d%s"):format(run_len, run_ch)
  else
    out[#out + 1] = string.rep(run_ch, run_len)
  end
end

--- Encode an RGB pixel grid `{ width, height, pixels }` as RAW unwrapped Sixel
--- (`ESC P q ... ESC \`). Intentionally emits NO `DCS tmux;` passthrough wrapper
--- so tmux 3.8 handles native Sixel clipping and nested tmux forwarding.
function M.encode_sixel(grid)
  local w = math.max(1, math.floor(grid.width or 1))
  local h = math.max(1, math.floor(grid.height or 1))
  local pixels = grid.pixels or {}

  -- Map pixels into a compact 6x6x6 palette, emitting definitions only for used colors.
  local palette_idx = {}
  local palette_defs = {}
  local indexed = {}
  local next_id = 0
  for i = 0, w * h - 1 do
    local r = pixels[i * 3 + 1] or 0
    local g = pixels[i * 3 + 2] or 0
    local b = pixels[i * 3 + 3] or 0
    local qr, qg, qb = quantize_6(r), quantize_6(g), quantize_6(b)
    local key = qr * 36 + qg * 6 + qb
    local cid = palette_idx[key]
    if cid == nil then
      cid = next_id
      next_id = next_id + 1
      palette_idx[key] = cid
      palette_defs[#palette_defs + 1] = ("#%d;2;%d;%d;%d"):format(cid, qr * 20, qg * 20, qb * 20)
    end
    indexed[i + 1] = cid
  end

  local out = { ESC, 'P9;0q"1;1;', tostring(w), ";", tostring(h), table.concat(palette_defs) }

  for band_y = 0, h - 1, 6 do
    local band_colors = {}
    local color_list = {}
    local max_dy = math.min(5, h - 1 - band_y)
    for dy = 0, max_dy do
      local row_off = (band_y + dy) * w
      for x = 1, w do
        local cid = indexed[row_off + x]
        if not band_colors[cid] then
          band_colors[cid] = true
          color_list[#color_list + 1] = cid
        end
      end
    end
    for ci, cid in ipairs(color_list) do
      if ci > 1 then
        out[#out + 1] = "$"
      end
      out[#out + 1] = "#" .. tostring(cid)
      local run_ch = nil
      local run_len = 0
      for x = 1, w do
        local mask = 0
        for dy = 0, max_dy do
          if indexed[(band_y + dy) * w + x] == cid then
            mask = bit.bor(mask, bit.lshift(1, dy))
          end
        end
        local ch = string.char(63 + mask)
        if ch == run_ch then
          run_len = run_len + 1
        else
          sxl_rle(run_ch, run_len, out)
          run_ch = ch
          run_len = 1
        end
      end
      sxl_rle(run_ch, run_len, out)
    end
    if band_y + 6 < h then
      out[#out + 1] = "-"
    end
  end

  out[#out + 1] = ESC .. "\\"
  return table.concat(out)
end

local function to_base64(png_bytes_or_b64, is_base64)
  if is_base64 then
    return png_bytes_or_b64
  end
  if vim.base64 and vim.base64.encode then
    return vim.base64.encode(png_bytes_or_b64)
  end
  return png_bytes_or_b64
end

--- Encode a PNG payload using the Kitty Graphics Protocol (`a=T,f=100`) with
--- 4096-byte base64 chunking.
function M.encode_kitty(png_bytes_or_b64, opts)
  opts = opts or {}
  local b64 = to_base64(png_bytes_or_b64, opts.is_base64)
  local id = opts.id or M.alloc_kitty_id()
  local placement = opts.placement_id or 1
  local cols = opts.cols
  local rows = opts.rows
  local chunk_size = opts.chunk_size or 4096

  local header_parts = {
    "a=T",
    "f=100",
    "i=" .. tostring(id),
    "p=" .. tostring(placement),
    "C=1",
    "q=2",
  }
  if cols and cols > 0 then
    header_parts[#header_parts + 1] = "c=" .. tostring(math.floor(cols))
  end
  if rows and rows > 0 then
    header_parts[#header_parts + 1] = "r=" .. tostring(math.floor(rows))
  end
  if opts.src_x and opts.src_x >= 0 then
    header_parts[#header_parts + 1] = "x=" .. tostring(math.floor(opts.src_x))
  end
  if opts.src_y and opts.src_y >= 0 then
    header_parts[#header_parts + 1] = "y=" .. tostring(math.floor(opts.src_y))
  end
  if opts.src_w and opts.src_w > 0 then
    header_parts[#header_parts + 1] = "w=" .. tostring(math.floor(opts.src_w))
  end
  if opts.src_h and opts.src_h > 0 then
    header_parts[#header_parts + 1] = "h=" .. tostring(math.floor(opts.src_h))
  end

  local out = {}
  local pos = 1
  local total = #b64
  local first = true
  if total == 0 then
    header_parts[#header_parts + 1] = "m=0"
    return ESC .. "_G" .. table.concat(header_parts, ",") .. ";" .. ESC .. "\\"
  end
  while pos <= total do
    local chunk = b64:sub(pos, pos + chunk_size - 1)
    pos = pos + chunk_size
    local more = pos <= total and 1 or 0
    if first then
      header_parts[#header_parts + 1] = "m=" .. tostring(more)
      out[#out + 1] = ESC .. "_G" .. table.concat(header_parts, ",") .. ";" .. chunk .. ESC .. "\\"
      first = false
    else
      out[#out + 1] = ESC .. "_Gm=" .. tostring(more) .. ";" .. chunk .. ESC .. "\\"
    end
  end
  return table.concat(out)
end

--- Encode a Kitty Graphics Protocol delete command for a specific image ID.
function M.encode_kitty_delete(id)
  return ESC .. "_Ga=d,d=i,i=" .. tostring(id) .. ",q=2" .. ESC .. "\\"
end

--- Encode a Kitty Graphics Protocol clear-all command.
function M.encode_kitty_clear_all()
  return ESC .. "_Ga=d,d=a,q=2" .. ESC .. "\\"
end

--- Encode a PNG payload as an iTerm2 Inline Image (`OSC 1337`).
function M.encode_iterm2(png_bytes_or_b64, opts)
  opts = opts or {}
  local b64 = to_base64(png_bytes_or_b64, opts.is_base64)
  local params = { "inline=1" }
  if opts.cols and opts.cols > 0 then
    params[#params + 1] = "width=" .. tostring(math.floor(opts.cols))
  end
  if opts.rows and opts.rows > 0 then
    params[#params + 1] = "height=" .. tostring(math.floor(opts.rows))
  end
  params[#params + 1] = "preserveAspectRatio=" .. (opts.preserve_aspect and "1" or "0")
  return ESC .. "]1337;File=" .. table.concat(params, ";") .. ":" .. b64 .. BEL
end

local function octant_hl(fg_hex, bg_hex)
  local name = ("CodeTracerGfx_%s_%s"):format(fg_hex, bg_hex)
  if not M._hl_cache[name] then
    vim.api.nvim_set_hl(0, name, { fg = "#" .. fg_hex, bg = "#" .. bg_hex })
    M._hl_cache[name] = true
  end
  return name
end

local function rgb_hex(r, g, b)
  return ("%02x%02x%02x"):format(
    math.max(0, math.min(255, math.floor(r or 0))),
    math.max(0, math.min(255, math.floor(g or 0))),
    math.max(0, math.min(255, math.floor(b or 0)))
  )
end

--- Encode an RGB pixel grid into Neovim extmark `virt_lines` using 24-bit
--- TrueColor half-block cells (`▀`, fg = upper pixel, bg = lower pixel).
function M.encode_octant_lines(grid, cols, rows)
  cols = math.max(1, math.floor(cols or grid.width or 1))
  rows = math.max(1, math.floor(rows or math.ceil((grid.height or 2) / 2)))
  local scaled = M.crop_and_scale_grid(grid, 0, grid.height, cols, rows * 2)
  local px = scaled.pixels
  local virt_lines = {}
  for r = 0, rows - 1 do
    local chunks = {}
    local y_top = r * 2
    local y_bot = y_top + 1
    local cur_hl = nil
    local cur_text = {}
    for c = 0, cols - 1 do
      local it = (y_top * cols + c) * 3
      local ib = (y_bot * cols + c) * 3
      local fg = rgb_hex(px[it + 1], px[it + 2], px[it + 3])
      local bg = rgb_hex(px[ib + 1], px[ib + 2], px[ib + 3])
      local hl = octant_hl(fg, bg)
      if hl == cur_hl then
        cur_text[#cur_text + 1] = "▀"
      else
        if cur_hl then
          chunks[#chunks + 1] = { table.concat(cur_text), cur_hl }
        end
        cur_hl = hl
        cur_text = { "▀" }
      end
    end
    if cur_hl then
      chunks[#chunks + 1] = { table.concat(cur_text), cur_hl }
    end
    virt_lines[#virt_lines + 1] = chunks
  end
  return virt_lines
end

-- ---------------------------------------------------------------------------
-- Backend detection & selection
-- ---------------------------------------------------------------------------

--- The image.nvim module, if installed, set up, and enabled.
local function image_nvim_module()
  if state.opts.images == false then
    return nil
  end
  local ok, image = pcall(require, "image")
  if not ok or type(image) ~= "table" or type(image.from_file) ~= "function" then
    return nil
  end
  if type(image.clear) == "function" and not pcall(image.clear, "codetracer.nvim-probe") then
    return nil
  end
  if type(image.is_enabled) == "function" and image.is_enabled() == false then
    return nil
  end
  return image
end

--- The image.nvim plugin table, if installed and usable (backwards compatible).
function M.backend()
  if state.opts.images == false then
    return nil
  end
  local b = state.opts.images_backend
  if b ~= nil and b ~= "auto" and b ~= "image.nvim" then
    return nil
  end
  return image_nvim_module()
end

--- Detect the best graphics backend for an environment table (`vim.env` by default).
--- Order: image.nvim → kitty → sixel (including tmux 3.8 native Sixel) → iterm2 → octant.
function M.detect_backend(env, has_image_nvim)
  if has_image_nvim == nil then
    has_image_nvim = image_nvim_module() ~= nil
  end
  if has_image_nvim then
    return "image.nvim"
  end
  env = env or vim.env
  local term = (env.TERM or ""):lower()
  local prog = (env.TERM_PROGRAM or ""):lower()
  if (env.KITTY_WINDOW_ID and env.KITTY_WINDOW_ID ~= "") or term:find("kitty", 1, true) then
    return "kitty"
  end
  if prog:find("ghostty", 1, true) or prog:find("wezterm", 1, true) or term:find("ghostty", 1, true) then
    return "kitty"
  end
  if (env.TMUX and env.TMUX ~= "") or term:find("sixel", 1, true) or term:find("mlterm", 1, true) then
    return "sixel"
  end
  if term:find("foot", 1, true) or term:find("yaft", 1, true) then
    return "sixel"
  end
  if prog == "iterm.app" or (env.ITERM_SESSION_ID and env.ITERM_SESSION_ID ~= "") then
    return "iterm2"
  end
  return "octant"
end

--- Resolve the active graphics backend given `opts` (`state.opts` by default).
--- Returns `"image.nvim" | "sixel" | "kitty" | "iterm2" | "octant" | nil`.
function M.resolve_backend(opts, env)
  opts = opts or state.opts or {}
  if opts.images == false or opts.images_backend == false or opts.images_backend == "none" then
    return nil
  end
  local wanted = opts.images_backend
  if wanted == "image.nvim" then
    return image_nvim_module() and "image.nvim" or nil
  end
  if wanted == "sixel" or wanted == "kitty" or wanted == "iterm2" or wanted == "octant" then
    return wanted
  end
  if image_nvim_module() then
    return "image.nvim"
  end
  -- In headless mode without an explicit `images_backend` or injected `env`,
  -- stay text-only unless image.nvim is active (preserves unit & image_nvim specs).
  if env == nil and #vim.api.nvim_list_uis() == 0 then
    return nil
  end
  return M.detect_backend(env or vim.env, false)
end

--- The media to declare at `initialize`.
function M.media()
  if M.resolve_backend() ~= nil then
    return { "text", "image" }
  end
  return { "text" }
end

--- Whether the server said it will send images (its answer to `initialize`).
function M.server_sends_images()
  local info = state.conn and state.conn.info
  local media = info and info.capabilities and info.capabilities.media or {}
  return vim.tbl_contains(media, "image")
end

-- ---------------------------------------------------------------------------
-- Terminal writer & window-clipped placement
-- ---------------------------------------------------------------------------

function M.alloc_kitty_id()
  local id = M._next_kitty_id
  M._next_kitty_id = id + 1
  return id
end

--- Inject a custom escape writer (used by headless tests to capture emitted bytes).
--- Pass `nil` to restore the default terminal writer.
function M.set_writer(fn)
  M._writer = fn
end

--- Write raw terminal escape bytes via the injected writer, `nvim_ui_send`, or `/dev/tty`.
function M.write_escape(bytes)
  if type(bytes) ~= "string" or bytes == "" then
    return false
  end
  if M._writer then
    M._writer(bytes)
    return true
  end
  if type(vim.api.nvim_ui_send) == "function" and #vim.api.nvim_list_uis() > 0 then
    local ok = pcall(vim.api.nvim_ui_send, bytes)
    if ok then
      return true
    end
  end
  local f = io.open("/dev/tty", "wb")
  if f then
    f:write(bytes)
    f:flush()
    f:close()
    return true
  end
  return false
end

--- Wrap a graphics payload with cursor save, 1-based terminal CUP, and restore.
function M.place_escape(screen_row, screen_col, payload)
  local r = math.max(1, math.floor(screen_row or 1))
  local c = math.max(1, math.floor(screen_col or 1))
  return ("%s[s%s[%d;%dH%s%s[u"):format(ESC, ESC, r, c, payload, ESC)
end

--- Compute the inner screen rectangle of `win` (1-based screen coordinates).
function M.window_rect(win)
  if win == nil or not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local pos = vim.fn.win_screenpos(win)
  local row = (pos and pos[1] or 1)
  local col = (pos and pos[2] or 1)
  local width = vim.api.nvim_win_get_width(win)
  local height = vim.api.nvim_win_get_height(win)
  local has_winbar = vim.wo[win].winbar ~= nil and vim.wo[win].winbar ~= ""
  if has_winbar then
    row = row + 1
  end
  local view = vim.api.nvim_win_call(win, function()
    return vim.fn.winsaveview()
  end)
  local botline = vim.api.nvim_win_call(win, function()
    return vim.fn.line("w$")
  end)
  return {
    row = row,
    col = col,
    width = math.max(1, width),
    height = math.max(1, height),
    topline = view and view.topline or 1,
    botline = botline or (view and view.topline or 1) + height - 1,
  }
end

-- ---------------------------------------------------------------------------
-- Shared renderer bridge (`ct-md-tui` / `ct-rich-render` + stdlib Python PNG crop)
-- ---------------------------------------------------------------------------

--- Locate CodeTracer's shared Rich HTML renderer (`ct-md-tui` / `ct-rich-render`).
function M.find_renderer()
  local configured = state.opts and state.opts.graphics_renderer
  if type(configured) == "string" and configured ~= "" and vim.fn.executable(configured) == 1 then
    return configured
  end
  local env_cmd = vim.env.CODETRACER_GRAPHICS_RENDERER
  if env_cmd and env_cmd ~= "" and vim.fn.executable(env_cmd) == 1 then
    return env_cmd
  end
  local candidates = {
    "/tmp/ct-md-tui-iterm",
    "/tmp/ct-md-tui",
    "ct-md-tui",
    "ct-rich-render",
  }
  for _, c in ipairs(candidates) do
    if vim.fn.executable(c) == 1 then
      return c
    end
  end
  return nil
end

local PY_PNG_HELPER = [[
import struct, sys, zlib

def read_png(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a png")
    pos = 8
    idat = bytearray()
    plte = None
    w = h = bd = ct = 0
    while pos + 8 <= len(data):
        ln, kind = struct.unpack(">I4s", data[pos:pos + 8])
        chunk = data[pos + 8:pos + 8 + ln]
        pos += 12 + ln
        if kind == b"IHDR":
            w, h, bd, ct = struct.unpack(">IIBB", chunk[:10])
        elif kind == b"PLTE":
            plte = chunk
        elif kind == b"IDAT":
            idat.extend(chunk)
        elif kind == b"IEND":
            break
    raw = zlib.decompress(bytes(idat))
    bpp = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[ct]
    stride = w * bpp
    out = bytearray(h * stride)
    prev = bytes(stride)
    p = 0
    for y in range(h):
        ft = raw[p]
        p += 1
        row = bytearray(raw[p:p + stride])
        p += stride
        if ft == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xff
        elif ft == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xff
        elif ft == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xff
        elif ft == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                pa = abs(b - c)
                pb = abs(a - c)
                pc = abs(a + b - 2 * c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xff
        out[y * stride:(y + 1) * stride] = row
        prev = row
    rgb = bytearray(w * h * 3)
    di = 0
    if ct == 2:
        rgb[:] = out
    elif ct == 6:
        for i in range(0, len(out), 4):
            rgb[di] = out[i]
            rgb[di + 1] = out[i + 1]
            rgb[di + 2] = out[i + 2]
            di += 3
    elif ct == 0:
        for v in out:
            rgb[di] = rgb[di + 1] = rgb[di + 2] = v
            di += 3
    elif ct == 4:
        for i in range(0, len(out), 2):
            v = out[i]
            rgb[di] = rgb[di + 1] = rgb[di + 2] = v
            di += 3
    elif ct == 3 and plte:
        for idx in out:
            o = idx * 3
            rgb[di] = plte[o]
            rgb[di + 1] = plte[o + 1]
            rgb[di + 2] = plte[o + 2]
            di += 3
    return w, h, rgb

def write_png(path, w, h, rgb):
    def chunk(kind, payload):
        body = kind + payload
        return struct.pack(">I", len(payload)) + body + struct.pack(">I", zlib.crc32(body) & 0xffffffff)
    raw = bytearray()
    stride = w * 3
    for y in range(h):
        raw.append(0)
        raw.extend(rgb[y * stride:(y + 1) * stride])
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    with open(path, "wb") as f:
        idat = chunk(b"IDAT", zlib.compress(bytes(raw), 1))
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + idat + chunk(b"IEND", b""))

mode = sys.argv[1]
src_path = sys.argv[2]
scroll_y = int(sys.argv[3])
view_h = int(sys.argv[4])
out_w = int(sys.argv[5])
out_h = int(sys.argv[6])
out_path = sys.argv[7]
w, h, rgb = read_png(src_path)
max_scroll = max(0, h - view_h)
sy0 = max(0, min(max_scroll, scroll_y))
ch = max(1, min(view_h, h - sy0))
res = bytearray(out_w * out_h * 3)
di = 0
for y in range(out_h):
    sy = sy0 + min(ch - 1, (y * ch) // out_h)
    rb = sy * w * 3
    for x in range(out_w):
        sx = min(w - 1, (x * w) // out_w)
        si = rb + sx * 3
        res[di] = rgb[si]
        res[di + 1] = rgb[si + 1]
        res[di + 2] = rgb[si + 2]
        di += 3
if mode == "png":
    write_png(out_path, out_w, out_h, res)
elif mode == "rgb":
    with open(out_path, "wb") as f:
        f.write(struct.pack(">II", out_w, out_h))
        f.write(res)
]]

--- Crop & resize a PNG on disk using Python 3 stdlib (zero external packages).
--- `mode` is `"png"` (returns cropped PNG bytes) or `"rgb"` (returns pixel grid).
function M.crop_png_file(png_path, scroll_px, view_h, out_w, out_h, mode)
  if vim.fn.executable("python3") ~= 1 or vim.fn.filereadable(png_path) ~= 1 then
    return nil
  end
  local out_path = vim.fn.tempname() .. (mode == "png" and ".png" or ".rgb")
  local res = vim.fn.system({
    "python3",
    "-c",
    PY_PNG_HELPER,
    mode or "rgb",
    png_path,
    tostring(math.max(0, math.floor(scroll_px or 0))),
    tostring(math.max(1, math.floor(view_h or 1))),
    tostring(math.max(1, math.floor(out_w or 1))),
    tostring(math.max(1, math.floor(out_h or 1))),
    out_path,
  })
  if vim.v.shell_error ~= 0 then
    pcall(os.remove, out_path)
    return nil, res
  end
  local f = io.open(out_path, "rb")
  if not f then
    return nil
  end
  local bytes = f:read("*a")
  f:close()
  pcall(os.remove, out_path)
  if mode == "png" then
    return bytes
  end
  if not bytes or #bytes < 8 then
    return nil
  end
  local rw = read_u32be(bytes, 1)
  local rh = read_u32be(bytes, 5)
  local pixels = {}
  for i = 9, #bytes do
    pixels[i - 8] = bytes:byte(i)
  end
  return { width = rw, height = rh, pixels = pixels }
end

--- Render an HTML/Markdown/Org file, inline HTML, or built-in view into a
--- cached PNG (via `ct-md-tui` when present) or synthetic tall pixel grid.
function M.render_source(source, opts)
  opts = opts or {}
  local theme = opts.theme or "dark"
  local px_w = math.max(160, math.floor(opts.px_width or 640))
  local px_h = math.max(160, math.floor(opts.px_height or 960))
  local use_renderer = opts.use_renderer ~= false

  if source.grid then
    return {
      grid = source.grid,
      width = source.grid.width,
      height = source.grid.height,
    }
  end

  if source.png_bytes then
    local w, h = M.parse_png_dimensions(source.png_bytes)
    return {
      png_bytes = source.png_bytes,
      width = w or px_w,
      height = h or px_h,
    }
  end

  if source.png_base64 then
    local bytes = vim.base64 and vim.base64.decode and vim.base64.decode(source.png_base64) or nil
    if bytes then
      local w, h = M.parse_png_dimensions(bytes)
      return {
        png_bytes = bytes,
        png_base64 = source.png_base64,
        width = w or px_w,
        height = h or px_h,
      }
    end
  end

  if source.png_path and vim.fn.filereadable(source.png_path) == 1 then
    local f = io.open(source.png_path, "rb")
    if f then
      local bytes = f:read("*a")
      f:close()
      local w, h = M.parse_png_dimensions(bytes)
      return {
        png_path = source.png_path,
        png_bytes = bytes,
        width = w or px_w,
        height = h or px_h,
      }
    end
  end

  local renderer = use_renderer and M.find_renderer() or nil
  if renderer then
    local cache_key = table.concat({
      renderer,
      source.file or "",
      source.view or "",
      source.html and tostring(#source.html) or "",
      tostring(px_w),
      theme,
    }, "|")
    local cached = M._render_cache[cache_key]
    if cached and cached.png_path and vim.fn.filereadable(cached.png_path) == 1 then
      return cached
    end

    local out_png = vim.fn.tempname() .. ".png"
    local temp_html = nil
    local cmd = { renderer }
    if source.file and vim.fn.filereadable(source.file) == 1 then
      cmd[#cmd + 1] = source.file
    elseif source.html then
      temp_html = vim.fn.tempname() .. ".html"
      local hf = io.open(temp_html, "wb")
      if hf then
        hf:write(source.html)
        hf:close()
      end
      cmd[#cmd + 1] = temp_html
    elseif source.view == "visualizer" then
      cmd[#cmd + 1] = "--html-demo"
    elseif source.view == "eventlog" then
      cmd[#cmd + 1] = "--event-log-demo"
    elseif vim.fn.filereadable("/tmp/ct-demos/tall-graphical-demo.html") == 1 then
      cmd[#cmd + 1] = "/tmp/ct-demos/tall-graphical-demo.html"
    else
      cmd[#cmd + 1] = "--html-demo"
    end
    cmd[#cmd + 1] = "--export-png"
    cmd[#cmd + 1] = out_png
    cmd[#cmd + 1] = "--width"
    cmd[#cmd + 1] = tostring(px_w)
    cmd[#cmd + 1] = "--theme=" .. theme

    vim.fn.system(cmd)
    if temp_html then
      pcall(os.remove, temp_html)
    end
    if vim.v.shell_error == 0 and vim.fn.filereadable(out_png) == 1 then
      local f = io.open(out_png, "rb")
      if f then
        local bytes = f:read("*a")
        f:close()
        local w, h = M.parse_png_dimensions(bytes)
        local entry = {
          png_path = out_png,
          png_bytes = bytes,
          width = w or px_w,
          height = h or px_h,
        }
        M._render_cache[cache_key] = entry
        return entry
      end
    end
    pcall(os.remove, out_png)
  end

  local grid = M.synthetic_grid(source.view or "tall", math.min(px_w, 320), px_h, theme)
  return {
    grid = grid,
    width = grid.width,
    height = grid.height,
  }
end

-- ---------------------------------------------------------------------------
-- Emit a rendered graphic into a screen rectangle using the chosen backend
-- ---------------------------------------------------------------------------

local function ensure_png_bytes(rendered, scroll_px, view_h, target_w, target_h)
  if rendered.grid then
    local cropped = M.crop_and_scale_grid(rendered.grid, scroll_px, view_h, target_w, target_h)
    return M.encode_png(cropped), cropped
  end
  if
    rendered.png_path and (scroll_px and scroll_px > 0 or (view_h and rendered.height and view_h < rendered.height))
  then
    local cropped_png = M.crop_png_file(rendered.png_path, scroll_px, view_h, target_w, target_h, "png")
    if cropped_png then
      return cropped_png, nil
    end
  end
  return rendered.png_bytes, nil
end

local function ensure_grid(rendered, scroll_px, view_h, target_w, target_h)
  if rendered.grid then
    return M.crop_and_scale_grid(rendered.grid, scroll_px, view_h, target_w, target_h)
  end
  local path = rendered.png_path
  local temp_path = nil
  if not path and rendered.png_bytes then
    temp_path = vim.fn.tempname() .. ".png"
    local f = io.open(temp_path, "wb")
    if f then
      f:write(rendered.png_bytes)
      f:close()
      path = temp_path
    end
  end
  local grid = path and M.crop_png_file(path, scroll_px, view_h, target_w, target_h, "rgb") or nil
  if temp_path then
    pcall(os.remove, temp_path)
  end
  if grid then
    return grid
  end
  return M.synthetic_grid("tall", target_w, target_h, "dark")
end

--- Emit a rendered graphic at `(screen_row, screen_col)` sized to `(cols, rows)`.
--- Returns `{ backend, payload, virt_lines, kitty_id }`.
function M.emit_graphic(backend, rendered, opts)
  opts = opts or {}
  local cols = math.max(1, math.floor(opts.cols or 40))
  local rows = math.max(1, math.floor(opts.rows or 10))
  local cell_w = opts.cell_px_w or 8
  local cell_h = opts.cell_px_h or 16
  local scroll_px = opts.scroll_px or 0
  local view_h = opts.view_h or (rows * cell_h)
  local screen_row = opts.screen_row or 1
  local screen_col = opts.screen_col or 1

  if backend == "octant" then
    local grid = ensure_grid(rendered, scroll_px, view_h, cols, rows * 2)
    return {
      backend = "octant",
      virt_lines = M.encode_octant_lines(grid, cols, rows),
    }
  elseif backend == "sixel" then
    local target_w = math.min(cols * cell_w, 640)
    local target_h = math.min(rows * cell_h, 640)
    local grid = ensure_grid(rendered, scroll_px, view_h, target_w, target_h)
    local payload = M.encode_sixel(grid)
    local esc = M.place_escape(screen_row, screen_col, payload)
    M.write_escape(esc)
    return {
      backend = "sixel",
      payload = payload,
      escape = esc,
    }
  elseif backend == "kitty" then
    local kitty_id = opts.kitty_id or M.alloc_kitty_id()
    local target_w = math.min(cols * cell_w, 800)
    local target_h = math.min(rows * cell_h, 800)
    local png_bytes = ensure_png_bytes(rendered, scroll_px, view_h, target_w, target_h)
    local payload = M.encode_kitty(png_bytes, {
      id = kitty_id,
      placement_id = opts.placement_id or 1,
      cols = cols,
      rows = rows,
    })
    local esc = M.place_escape(screen_row, screen_col, payload)
    M.write_escape(esc)
    return {
      backend = "kitty",
      kitty_id = kitty_id,
      payload = payload,
      escape = esc,
    }
  elseif backend == "iterm2" then
    local target_w = math.min(cols * cell_w, 800)
    local target_h = math.min(rows * cell_h, 800)
    local png_bytes = ensure_png_bytes(rendered, scroll_px, view_h, target_w, target_h)
    local payload = M.encode_iterm2(png_bytes, {
      cols = cols,
      rows = rows,
    })
    local esc = M.place_escape(screen_row, screen_col, payload)
    M.write_escape(esc)
    return {
      backend = "iterm2",
      payload = payload,
      escape = esc,
    }
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- Placement tracking & automatic cleanup
-- ---------------------------------------------------------------------------

local function track_placement(buf, id, rec)
  M._placements[buf] = M._placements[buf] or {}
  M._placements[buf][id] = rec
end

local function untrack_placement(buf, id)
  local map = M._placements[buf]
  if not map then
    return
  end
  local rec = map[id]
  if rec then
    if rec.kitty_id then
      M.write_escape(M.encode_kitty_delete(rec.kitty_id))
    end
    if rec.image_obj and type(rec.image_obj.clear) == "function" then
      pcall(rec.image_obj.clear, rec.image_obj)
    end
    if rec.temp_path then
      pcall(os.remove, rec.temp_path)
    end
    map[id] = nil
  end
  if next(map) == nil then
    M._placements[buf] = nil
  end
end

--- Clear all tracked protocol placements for a buffer (e.g. on BufHidden / WinClosed).
function M.clear_buffer(buf)
  local map = M._placements[buf]
  if not map then
    return
  end
  local ids = vim.tbl_keys(map)
  for _, id in ipairs(ids) do
    untrack_placement(buf, id)
  end
end

--- Clear all tracked protocol placements for a window.
function M.clear_window(win)
  if win == nil then
    return
  end
  for buf, map in pairs(M._placements) do
    for _, rec in pairs(map) do
      if rec.win == win then
        if rec.kitty_id then
          M.write_escape(M.encode_kitty_delete(rec.kitty_id))
          rec.kitty_id = nil
        end
        rec.visible = false
        rec.win = nil
      end
    end
    if next(map) == nil then
      M._placements[buf] = nil
    end
  end
end

--- Clear every active placement across all buffers (called on VimLeavePre).
function M.clear_all()
  local bufs = vim.tbl_keys(M._placements)
  for _, buf in ipairs(bufs) do
    M.clear_buffer(buf)
  end
end

-- ---------------------------------------------------------------------------
-- Nested Inline Graphics API (anchors graphics inside any CodeTracer panel)
-- ---------------------------------------------------------------------------

local function blank_virt_lines(rows, alt_text)
  local lines = {}
  for i = 1, math.max(1, rows) do
    if i == 1 and alt_text and alt_text ~= "" then
      lines[i] = { { alt_text, "Comment" } }
    else
      lines[i] = { { "", "Normal" } }
    end
  end
  return lines
end

--- Compute the visual screen row (relative to window top, 0-based) where a
--- nested graphic anchored below 1-based `anchor_line` begins, accounting for
--- `topline` and any earlier nested graphics' virtual lines.
local function nested_relative_row(pane, anchor_line, topline)
  local rel = (anchor_line - topline) + 1
  for _, entry in pairs(pane.nested_graphics or {}) do
    if entry.line < anchor_line and entry.line >= topline then
      rel = rel + entry.height_rows
    end
  end
  return rel
end

local function paint_nested_entry(pane, entry, win)
  local buf = pane.buf
  if buf == nil or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local line_count = vim.api.nvim_buf_line_count(buf)
  local anchor_line = math.max(1, math.min(line_count, math.floor(entry.line or 1)))
  entry.line = anchor_line

  local backend = entry.backend or M.resolve_backend() or M.detect_backend(vim.env, false)
  local rect = win and M.window_rect(win) or nil
  local cols = entry.width_cols or (rect and rect.width) or math.max(1, pane.width or 40)
  if rect then
    cols = math.min(cols, rect.width)
  end
  local rows = math.max(1, math.floor(entry.height_rows or 6))

  if entry.rendered == nil then
    entry.rendered = M.render_source(entry.spec, {
      px_width = cols * (entry.cell_px_w or 8),
      px_height = rows * (entry.cell_px_h or 16),
      theme = entry.theme or "dark",
      use_renderer = entry.spec.use_renderer,
    })
  end

  if backend == "octant" then
    local res = M.emit_graphic("octant", entry.rendered, {
      cols = cols,
      rows = rows,
      scroll_px = entry.scroll_px or 0,
      cell_px_w = entry.cell_px_w or 8,
      cell_px_h = entry.cell_px_h or 16,
    })
    entry.extmark_id = vim.api.nvim_buf_set_extmark(buf, M.nested_ns, anchor_line - 1, 0, {
      id = entry.extmark_id,
      virt_lines = res.virt_lines,
      virt_lines_above = false,
    })
    entry.visible = rect ~= nil and anchor_line >= rect.topline and anchor_line <= rect.botline
    entry.last_backend = "octant"
    return
  end

  -- Reserve clean virtual lines so panel text flows cleanly above and below.
  entry.extmark_id = vim.api.nvim_buf_set_extmark(buf, M.nested_ns, anchor_line - 1, 0, {
    id = entry.extmark_id,
    virt_lines = blank_virt_lines(rows, entry.alt_text),
    virt_lines_above = false,
  })

  if rect == nil then
    if entry.kitty_id then
      M.write_escape(M.encode_kitty_delete(entry.kitty_id))
      entry.kitty_id = nil
    end
    entry.visible = false
    return
  end

  -- Viewport visibility culling: hide nested graphics scrolled outside [topline .. botline]
  -- or whose virtual rows fall completely outside the window height.
  local rel_top = nested_relative_row(pane, anchor_line, rect.topline)
  local rel_bot = rel_top + rows - 1
  if anchor_line < rect.topline or rel_top >= rect.height or rel_bot < 0 then
    if entry.kitty_id then
      M.write_escape(M.encode_kitty_delete(entry.kitty_id))
      entry.kitty_id = nil
    end
    if entry.image_obj and type(entry.image_obj.clear) == "function" then
      pcall(entry.image_obj.clear, entry.image_obj)
      entry.image_obj = nil
    end
    entry.visible = false
    track_placement(buf, entry.id, { win = win, visible = false })
    return
  end

  local clip_top = math.max(0, -rel_top)
  local vis_start = math.max(0, rel_top)
  local vis_end = math.min(rect.height - 1, rel_bot)
  local vis_rows = vis_end - vis_start + 1
  if vis_rows <= 0 then
    entry.visible = false
    return
  end

  local cell_h = entry.cell_px_h or 16
  local effective_scroll = (entry.scroll_px or 0) + clip_top * cell_h
  local screen_row = rect.row + vis_start
  local screen_col = rect.col

  if backend == "image.nvim" then
    local mod = image_nvim_module()
    if mod then
      local png_bytes =
        ensure_png_bytes(entry.rendered, effective_scroll, vis_rows * cell_h, cols * 8, vis_rows * cell_h)
      if png_bytes then
        local path = entry.temp_path or (vim.fn.tempname() .. ".png")
        local f = io.open(path, "wb")
        if f then
          f:write(png_bytes)
          f:close()
          entry.temp_path = path
          if entry.image_obj and type(entry.image_obj.clear) == "function" then
            pcall(entry.image_obj.clear, entry.image_obj)
          end
          local ok, img = pcall(mod.from_file, path, {
            window = win,
            buffer = buf,
            x = 0,
            y = vis_start,
            width = cols,
            height = vis_rows,
          })
          if ok and img then
            entry.image_obj = img
            if type(img.render) == "function" then
              pcall(img.render, img)
            end
          end
        end
      end
      entry.visible = true
      entry.screen_row = screen_row
      entry.screen_col = screen_col
      entry.visible_rows = vis_rows
      track_placement(buf, entry.id, {
        win = win,
        visible = true,
        image_obj = entry.image_obj,
        temp_path = entry.temp_path,
      })
      return
    end
    backend = M.detect_backend(vim.env, false)
  end

  if entry.kitty_id and backend ~= "kitty" then
    M.write_escape(M.encode_kitty_delete(entry.kitty_id))
    entry.kitty_id = nil
  end
  local res = M.emit_graphic(backend, entry.rendered, {
    cols = cols,
    rows = vis_rows,
    scroll_px = effective_scroll,
    view_h = vis_rows * cell_h,
    screen_row = screen_row,
    screen_col = screen_col,
    kitty_id = entry.kitty_id,
    cell_px_w = entry.cell_px_w or 8,
    cell_px_h = cell_h,
  })
  entry.kitty_id = res and res.kitty_id or nil
  entry.last_backend = backend
  entry.last_escape = res and res.escape or nil
  entry.visible = true
  entry.screen_row = screen_row
  entry.screen_col = screen_col
  entry.visible_rows = vis_rows
  track_placement(buf, entry.id, {
    win = win,
    kitty_id = entry.kitty_id,
    visible = true,
  })
end

--- Anchor a nested inline graphic at `spec.line` inside any CodeTracer panel.
--- `spec` carries `{ id, line, height_rows, width_cols, scroll_px, alt_text,
--- backend }` plus one source (`png_base64`, `png_path`, `png_bytes`, `html`,
--- or `grid`).
function M.show_nested(session, pane, spec)
  if pane == nil or spec == nil then
    return nil
  end
  if not M._attached then
    M.attach()
  end
  local id = tostring(spec.id or ("nested-" .. tostring(spec.line or 1)))
  pane.nested_graphics = pane.nested_graphics or {}
  local existing = pane.nested_graphics[id]
  local entry = existing or { id = id }
  entry.session_id = session and session.id or nil
  entry.line = spec.line or 1
  entry.height_rows = math.max(1, math.floor(spec.height_rows or 6))
  entry.width_cols = spec.width_cols
  entry.scroll_px = spec.scroll_px or 0
  entry.alt_text = spec.alt_text
  entry.backend = spec.backend
  entry.theme = spec.theme
  entry.cell_px_w = spec.cell_px_w or 8
  entry.cell_px_h = spec.cell_px_h or 16
  entry.spec = spec
  entry.rendered = nil
  pane.nested_graphics[id] = entry

  -- Register pane buffer for scroll/resize/close tracking.
  if pane.buf and vim.api.nvim_buf_is_valid(pane.buf) then
    M._pane_by_buf = M._pane_by_buf or {}
    M._pane_by_buf[pane.buf] = pane
    local win = vim.fn.bufwinid(pane.buf)
    paint_nested_entry(pane, entry, win ~= -1 and win or nil)
  end
  return entry
end

--- Reconcile a pane's nested graphics with a `pane/content` `graphics` array.
function M.sync_nested(session, pane, graphics_list)
  if pane == nil then
    return
  end
  local keep = {}
  for idx, spec in ipairs(graphics_list or {}) do
    local id = tostring(spec.id or ("nested-" .. tostring(spec.line or idx)))
    keep[id] = true
    M.show_nested(session, pane, spec)
  end
  if pane.nested_graphics then
    for id in pairs(pane.nested_graphics) do
      if not keep[id] then
        M.clear_nested(pane, id)
      end
    end
  end
end

--- Remove one (`id`) or all nested graphics on `pane`.
function M.clear_nested(pane, id)
  if pane == nil or pane.nested_graphics == nil then
    return
  end
  local buf = pane.buf
  local targets = id and { tostring(id) } or vim.tbl_keys(pane.nested_graphics)
  for _, tid in ipairs(targets) do
    local entry = pane.nested_graphics[tid]
    if entry then
      if buf and vim.api.nvim_buf_is_valid(buf) and entry.extmark_id then
        pcall(vim.api.nvim_buf_del_extmark, buf, M.nested_ns, entry.extmark_id)
      end
      if entry.kitty_id then
        M.write_escape(M.encode_kitty_delete(entry.kitty_id))
        entry.kitty_id = nil
      end
      if entry.image_obj and type(entry.image_obj.clear) == "function" then
        pcall(entry.image_obj.clear, entry.image_obj)
      end
      if entry.temp_path then
        pcall(os.remove, entry.temp_path)
      end
      if buf then
        untrack_placement(buf, tid)
      end
      pane.nested_graphics[tid] = nil
    end
  end
  if next(pane.nested_graphics) == nil then
    pane.nested_graphics = nil
    if buf and M._pane_by_buf then
      M._pane_by_buf[buf] = nil
    end
  end
end

--- Re-evaluate viewport visibility and positions of all nested graphics in `win`.
function M.refresh_window(win)
  if win == nil or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local pane = M._pane_by_buf and M._pane_by_buf[buf] or nil
  if pane == nil or pane.nested_graphics == nil then
    return
  end
  -- Paint in ascending anchor-line order so stacked virtual-line offsets are exact.
  local ordered = {}
  for _, entry in pairs(pane.nested_graphics) do
    ordered[#ordered + 1] = entry
  end
  table.sort(ordered, function(a, b)
    return (a.line or 1) < (b.line or 1)
  end)
  for _, entry in ipairs(ordered) do
    paint_nested_entry(pane, entry, win)
  end
end

--- Register autocmds for scroll re-anchoring and placement cleanup.
function M.attach(group)
  local grp = group or vim.api.nvim_create_augroup("codetracer.images", { clear = true })
  M._attached = true
  vim.api.nvim_create_autocmd({ "WinScrolled", "WinResized", "VimResized" }, {
    group = grp,
    callback = function()
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        M.refresh_window(win)
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = grp,
    callback = function(ev)
      local win = tonumber(ev.match)
      if win then
        M.clear_window(win)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufHidden", "BufWipeout" }, {
    group = grp,
    callback = function(ev)
      if ev.buf then
        M.clear_buffer(ev.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = grp,
    callback = function()
      M.clear_all()
    end,
  })
end

-- ---------------------------------------------------------------------------
-- Top-level pane image (`pane/content` `image`, e.g. frameViewer)
-- ---------------------------------------------------------------------------

local function decode_base64(data)
  if vim.base64 and vim.base64.decode then
    return vim.base64.decode(data)
  end
  return nil
end

--- Draw a pane's `image` (from `pane/content`) below its text rows, in the
--- pane's window. A frame already shown is not drawn again.
function M.show(session, pane, image)
  local resolved = M.resolve_backend()
  if resolved == nil or image == nil or image.data == nil then
    return
  end
  if pane.image_frame == image.frame and (pane.image_obj or pane.image_placement) then
    return
  end
  local bytes = decode_base64(image.data)
  if bytes == nil then
    return
  end
  if not M._attached then
    M.attach()
  end

  local win = pane.buf and vim.fn.bufwinid(pane.buf) or -1
  local rows = 0
  for i in pairs(pane.rows or {}) do
    if pane.rows[i].text ~= "" then
      rows = math.max(rows, i + 1)
    end
  end

  if resolved == "image.nvim" then
    local backend = image_nvim_module()
    if backend == nil then
      return
    end
    local path = vim.fn.tempname() .. ".png"
    local f = io.open(path, "wb")
    if f == nil then
      return
    end
    f:write(bytes)
    f:close()
    M.clear(pane)
    pane.image_frame = image.frame
    pane.image_path = path
    if win == -1 then
      return
    end
    local ok, img = pcall(backend.from_file, path, {
      window = win,
      buffer = pane.buf,
      x = 0,
      y = rows,
      width = vim.api.nvim_win_get_width(win),
      height = math.max(1, vim.api.nvim_win_get_height(win) - rows),
    })
    if ok and img then
      pane.image_obj = img
      if type(img.render) == "function" then
        pcall(img.render, img)
        if img.is_rendered == false then
          vim.schedule(function()
            if pane.image_obj == img then
              vim.cmd("redraw")
              pcall(img.render, img)
            end
          end)
        end
      end
    end
    vim.api.nvim_exec_autocmds("User", {
      pattern = "CodeTracerImage",
      data = { session = session.id, pane = pane.name, frame = image.frame, path = path },
    })
    return
  end

  -- Built-in terminal graphics backends (sixel / kitty / iterm2 / octant)
  M.clear(pane)
  pane.image_frame = image.frame
  if win == -1 or pane.buf == nil or not vim.api.nvim_buf_is_valid(pane.buf) then
    return
  end
  local rect = M.window_rect(win)
  local avail_rows = math.max(1, rect.height - rows)
  local rendered = M.render_source({ png_bytes = bytes })
  local res = M.emit_graphic(resolved, rendered, {
    cols = rect.width,
    rows = avail_rows,
    screen_row = rect.row + rows,
    screen_col = rect.col,
  })
  pane.image_placement = res
  if resolved == "octant" and res and res.virt_lines then
    local anchor = math.max(0, math.min(vim.api.nvim_buf_line_count(pane.buf) - 1, rows - 1))
    pane.image_extmark = vim.api.nvim_buf_set_extmark(pane.buf, M.pane_ns, anchor, 0, {
      virt_lines = res.virt_lines,
      virt_lines_above = false,
    })
  end
  if res and res.kitty_id then
    track_placement(pane.buf, "pane-image", { win = win, kitty_id = res.kitty_id, visible = true })
  end
  vim.api.nvim_exec_autocmds("User", {
    pattern = "CodeTracerImage",
    data = { session = session.id, pane = pane.name, frame = image.frame, backend = resolved },
  })
end

--- Remove the image a pane shows.
function M.clear(pane)
  if pane.image_obj and type(pane.image_obj.clear) == "function" then
    pcall(pane.image_obj.clear, pane.image_obj)
  end
  pane.image_obj = nil
  if pane.image_placement and pane.image_placement.kitty_id then
    M.write_escape(M.encode_kitty_delete(pane.image_placement.kitty_id))
  end
  pane.image_placement = nil
  if pane.image_extmark and pane.buf and vim.api.nvim_buf_is_valid(pane.buf) then
    pcall(vim.api.nvim_buf_del_extmark, pane.buf, M.pane_ns, pane.image_extmark)
  end
  pane.image_extmark = nil
  if pane.buf then
    untrack_placement(pane.buf, "pane-image")
  end
  if pane.image_path then
    os.remove(pane.image_path)
    pane.image_path = nil
  end
end

-- ---------------------------------------------------------------------------
-- The frame viewer
-- ---------------------------------------------------------------------------

--- Show the frame viewer under the session's source window (it is not a
--- pane of the layout: the server offers it for a recording with graphics).
function M.open_frames(session)
  if session.graphics == nil or not session.graphics.available then
    local why = session.graphics and session.graphics.error
    vim.notify(
      "codetracer: this recording has no graphics to show" .. (why and (": " .. why) or ""),
      vim.log.levels.INFO
    )
    return
  end
  local panes = require("codetracer.panes")
  local pane = state.pane(session, M.PANE)
  local buf = panes.ensure_buf(session, pane)
  local win = vim.fn.bufwinid(buf)
  if win == -1 then
    local anchor = session.editor_win
    if anchor == nil or not vim.api.nvim_win_is_valid(anchor) then
      anchor = vim.api.nvim_get_current_win()
    end
    win = vim.api.nvim_open_win(buf, false, {
      split = "below",
      win = anchor,
      height = math.max(8, math.floor(vim.api.nvim_win_get_height(anchor) / 2)),
    })
    panes.style_window(win)
  end
  session.frames_open = true
  session.frames_win = win
  panes.report_size(session, pane, win)
end

function M.close_frames(session)
  local pane = session.panes[M.PANE]
  session.frames_open = false
  if pane == nil then
    return
  end
  M.clear(pane)
  M.clear_nested(pane)
  require("codetracer.panes").close(session, pane)
  if session.frames_win and vim.api.nvim_win_is_valid(session.frames_win) then
    pcall(vim.api.nvim_win_close, session.frames_win, true)
  end
  session.frames_win = nil
end

function M.toggle_frames(session)
  if session.frames_open and session.frames_win and vim.api.nvim_win_is_valid(session.frames_win) then
    M.close_frames(session)
  else
    M.open_frames(session)
  end
end

return M
