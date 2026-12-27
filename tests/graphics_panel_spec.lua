--- Headless unit & lifecycle tests for terminal graphics backends, tall viewport
--- clipping, nested inline panel graphics, and `:CodeTracerGraphics`.
--- Run: nvim --headless --clean -u NONE -c "luafile tests/graphics_panel_spec.lua"
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = vim.fn.getcwd() .. "/tests/?.lua;" .. package.path
vim.o.columns = 120
vim.o.lines = 40

local t = require("harness")
local ct = require("codetracer")
local state = require("codetracer.state")
local images = require("codetracer.images")
local panes = require("codetracer.panes")
local panel = require("codetracer.graphics_panel")

local ESC = "\27"
local BEL = "\7"

local function sample_grid(w, h)
  return images.synthetic_grid("tall", w or 16, h or 12, "dark")
end

t.case("backend auto-detection selects the right terminal graphics tier", function()
  t.eq(images.detect_backend({}, true), "image.nvim", "image.nvim wins when enabled")
  t.eq(images.detect_backend({ KITTY_WINDOW_ID = "1", TMUX = "/tmp/tmux" }, false), "kitty", "kitty window id")
  t.eq(images.detect_backend({ TERM_PROGRAM = "ghostty" }, false), "kitty", "ghostty")
  t.eq(images.detect_backend({ TERM_PROGRAM = "WezTerm" }, false), "kitty", "wezterm")
  t.eq(
    images.detect_backend({ TMUX = "/tmp/tmux-1000/default,123,0", TERM_PROGRAM = "iTerm.app" }, false),
    "sixel",
    "tmux 3.8 native sixel"
  )
  t.eq(images.detect_backend({ TERM = "mlterm" }, false), "sixel", "sixel-capable term")
  t.eq(images.detect_backend({ TERM_PROGRAM = "iTerm.app" }, false), "iterm2", "iTerm2 outside tmux")
  t.eq(images.detect_backend({ TERM = "xterm-256color" }, false), "octant", "truecolor octant fallback")

  state.opts = { images = true, images_backend = "sixel" }
  t.eq(images.resolve_backend(), "sixel", "explicit sixel backend")
  t.eq(images.media(), { "text", "image" }, "explicit backend declares image media")
  state.opts = { images = false, images_backend = "sixel" }
  t.eq(images.resolve_backend(), nil, "images = false disables graphics")
  t.eq(images.media(), { "text" }, "disabled images stay text-only")
  state.opts = {}
end)

t.case("pure Lua PNG encoder and IHDR parser round-trip dimensions", function()
  local grid = sample_grid(24, 36)
  local png = images.encode_png(grid)
  t.eq(png:sub(1, 8), "\137PNG\r\n\26\n", "PNG signature")
  local w, h = images.parse_png_dimensions(png)
  t.eq(w, 24, "parsed PNG width")
  t.eq(h, 36, "parsed PNG height")
  local bw, bh = images.parse_png_dimensions("not-a-png")
  t.eq(bw, nil, "invalid PNG width is nil")
  t.eq(bh, nil, "invalid PNG height is nil")
end)

t.case("all 4 built-in backends emit valid protocol sequences and extmarks", function()
  local grid = sample_grid(24, 18)
  local png = images.encode_png(grid)

  -- 1. Raw unwrapped Sixel (NO DCS tmux wrapper for tmux 3.8 native Sixel)
  local sixel = images.encode_sixel(grid)
  t.check(sixel:sub(1, 6) == ESC .. "P9;0q", "sixel starts with raw square-pixel DCS P9;0q")
  t.check(sixel:sub(-2) == ESC .. "\\", "sixel ends with ST")
  t.check(sixel:find(ESC .. "Ptmux;", 1, true) == nil, "sixel has NO tmux passthrough wrapper")
  t.check(sixel:find('"1;1;24;18', 1, true) ~= nil, "sixel carries raster dimensions")
  t.check(sixel:find("#0;2;", 1, true) ~= nil, "sixel defines RGB palette entries")

  -- 2. Kitty chunked APC + d=i delete
  local kitty = images.encode_kitty(png, { id = 42, placement_id = 1, cols = 20, rows = 8, chunk_size = 64 })
  t.check(kitty:find(ESC .. "_Ga=T,f=100,i=42,p=1,C=1,q=2,c=20,r=8,m=1;", 1, true) ~= nil, "kitty first chunk header")
  t.check(kitty:find(ESC .. "_Gm=0;", 1, true) ~= nil, "kitty final continuation chunk")
  local kdel = images.encode_kitty_delete(42)
  t.eq(kdel, ESC .. "_Ga=d,d=i,i=42,q=2" .. ESC .. "\\", "kitty delete sequence")

  -- 3. iTerm2 OSC 1337
  local iterm = images.encode_iterm2(png, { cols = 20, rows = 8 })
  t.check(iterm:sub(1, 12) == ESC .. "]1337;File=", "iterm2 OSC 1337 prefix")
  t.check(iterm:find("inline=1;width=20;height=8;preserveAspectRatio=0:", 1, true) ~= nil, "iterm2 dimensions")
  t.check(iterm:sub(-1) == BEL, "iterm2 terminates with BEL")

  -- 4. Octant / Half-Block TrueColor extmark virtual lines
  local vlines = images.encode_octant_lines(grid, 16, 6)
  t.eq(#vlines, 6, "octant produces exact row count")
  t.check(#vlines[1] >= 1, "octant row has highlighted chunks")
  local first_chunk = vlines[1][1]
  t.check(first_chunk[1]:find("▀", 1, true) ~= nil, "octant uses half-block glyphs")
  t.check(first_chunk[2]:match("^CodeTracerGfx_%x%x%x%x%x%x_%x%x%x%x%x%x$") ~= nil, "octant highlight group name")
  local hl_def = vim.api.nvim_get_hl(0, { name = first_chunk[2] })
  t.check(hl_def.fg ~= nil and hl_def.bg ~= nil, "octant highlight defines 24-bit fg and bg")
end)

t.case("tall viewport clipping clamps scroll offsets cleanly (0% -> 50% -> 100%)", function()
  local c_neg = images.clip_viewport(1200, 400, -100, 10)
  t.eq(c_neg.scroll_px, 0, "negative scroll clamps to 0")
  t.eq(c_neg.pct, 0, "top is 0%")
  t.eq(c_neg.max_scroll_px, 800, "max_scroll = total - view")

  local c_mid = images.clip_viewport(1200, 400, 400, 10)
  t.eq(c_mid.scroll_px, 400, "midpoint scroll preserved")
  t.eq(c_mid.pct, 50, "midpoint is 50%")

  local c_end = images.clip_viewport(1200, 400, 5000, 10)
  t.eq(c_end.scroll_px, 800, "overscroll clamps to max_scroll_px")
  t.eq(c_end.pct, 100, "bottom is 100%")
  t.check(c_end.thumb_top + c_end.thumb_len == 10, "scrollbar thumb reaches track bottom")

  local tall = sample_grid(20, 120)
  local sliced, clip = images.crop_and_scale_grid(tall, 60, 40, 20, 40)
  t.eq(sliced.width, 20, "cropped width")
  t.eq(sliced.height, 40, "cropped height")
  t.eq(clip.scroll_px, 60, "cropped scroll offset")
end)

t.case("nested inline graphics reserve virt_lines, cull off-screen on scroll, and clean up", function()
  ct.setup({ images = true, images_backend = "kitty" })
  local emitted = {}
  images.set_writer(function(bytes)
    emitted[#emitted + 1] = bytes
  end)

  local session = { id = 99, panes = {} }
  state.sessions[99] = session
  local pane = state.pane(session, "eventLog")
  local buf = panes.ensure_buf(session, pane)

  -- Open pane in a 40x16 split window so lines 3 and 25 cannot both fit at once.
  local win = vim.api.nvim_open_win(buf, true, { split = "right", width = 40 })
  vim.api.nvim_win_set_height(win, 16)

  local rows = {}
  for i = 0, 39 do
    rows[#rows + 1] = { index = i, text = ("Event #%02d — trace payload"):format(i + 1), spans = {} }
  end
  local g1 = sample_grid(16, 12)
  local g2 = sample_grid(16, 12)
  local png1 = vim.base64.encode(images.encode_png(g1))
  local png2 = vim.base64.encode(images.encode_png(g2))

  -- Deliver through panes.apply_content's `graphics` nested inline field!
  panes.apply_content(session, {
    session = 99,
    pane = "eventLog",
    width = 40,
    height = 40,
    full = true,
    rows = rows,
    graphics = {
      { id = "card-top", line = 3, height_rows = 4, width_cols = 30, png_base64 = png1, alt_text = "[Top Chart]" },
      { id = "card-bot", line = 25, height_rows = 4, width_cols = 30, png_base64 = png2, alt_text = "[Bottom Chart]" },
    },
  })

  local marks = vim.api.nvim_buf_get_extmarks(buf, images.nested_ns, 0, -1, { details = true })
  t.eq(#marks, 2, "two nested extmarks reserved in regular pane buffer")
  t.eq(marks[1][2], 2, "first nested graphic anchored at 0-based row 2 (line 3)")
  t.eq(#marks[1][4].virt_lines, 4, "first nested graphic reserves 4 virtual lines")
  t.eq(marks[2][2], 24, "second nested graphic anchored at 0-based row 24 (line 25)")
  t.eq(#marks[2][4].virt_lines, 4, "second nested graphic reserves 4 virtual lines")

  local top_entry = pane.nested_graphics["card-top"]
  local bot_entry = pane.nested_graphics["card-bot"]
  t.eq(top_entry.visible, true, "line 3 graphic is visible at topline=1")
  t.check(top_entry.kitty_id ~= nil, "visible graphic allocated a kitty id")
  t.eq(bot_entry.visible, false, "line 25 graphic is culled while off-screen")

  -- Scroll window down so topline = 20 (past line 3, showing line 25).
  local top_kid = top_entry.kitty_id
  emitted = {}
  vim.api.nvim_win_call(win, function()
    vim.fn.winrestview({ topline = 20, lnum = 25 })
  end)
  images.refresh_window(win)

  t.eq(top_entry.visible, false, "line 3 graphic culled after scrolling to topline=20")
  t.eq(bot_entry.visible, true, "line 25 graphic becomes visible after scrolling")
  local joined = table.concat(emitted)
  t.check(
    joined:find(images.encode_kitty_delete(top_kid), 1, true) ~= nil,
    "culled graphic emits Kitty d=i delete sequence"
  )
  t.check(
    joined:find(ESC .. "_Ga=T,f=100,i=" .. tostring(bot_entry.kitty_id), 1, true) ~= nil,
    "re-anchored graphic drawn"
  )

  -- Closing the window cleans up visible Kitty placements.
  local bot_kid = bot_entry.kitty_id
  emitted = {}
  vim.api.nvim_win_close(win, true)
  t.sleep(20)
  t.check(
    table.concat(emitted):find(images.encode_kitty_delete(bot_kid), 1, true) ~= nil,
    "WinClosed emits Kitty delete for active nested graphic"
  )

  -- Clearing nested graphics removes all extmarks cleanly.
  images.clear_nested(pane)
  t.eq(#vim.api.nvim_buf_get_extmarks(buf, images.nested_ns, 0, -1, {}), 0, "clear_nested deletes all extmarks")
  t.eq(pane.nested_graphics, nil, "pane.nested_graphics cleared")

  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  state.sessions[99] = nil
  images.set_writer(nil)
end)

t.case(":CodeTracerGraphics panel opens, scrolls, cycles backends/themes/views, and cleans up", function()
  local emitted = {}
  images.set_writer(function(bytes)
    emitted[#emitted + 1] = bytes
  end)

  -- Open custom panel using synthetic fixture (no external renderer required in CI)
  local st = panel.open("tall", { backend = "sixel", use_renderer = false, width = 50 })
  t.check(st ~= nil, "panel opened")
  t.eq(st.backend, "sixel", "initial backend is sixel")
  t.eq(st.theme, "dark", "initial theme is dark")
  t.eq(st.view, "tall", "initial view is tall")
  t.check(table.concat(emitted):find(ESC .. "P9;0q", 1, true) ~= nil, "panel emitted raw sixel")
  t.check(table.concat(emitted):find(ESC .. "Ptmux;", 1, true) == nil, "panel sixel is unwrapped for tmux 3.8")
  t.check(vim.wo[st.win].winbar:find("0%%", 1, true) ~= nil, "winbar shows initial 0% scroll indicator")

  -- Scroll down, page down, bottom (G), top (gg)
  local before = st.scroll_px
  panel.scroll_by(128)
  t.check(st.scroll_px > before, "scroll_by advances scroll_px")
  panel.scroll_to(st.total_h)
  t.eq(st.clip.pct, 100, "scroll to bottom hits 100%")
  panel.scroll_to(0)
  t.eq(st.scroll_px, 0, "scroll to top resets to 0")

  -- Cycle backend live: sixel -> kitty -> iterm2 -> octant
  emitted = {}
  t.eq(panel.cycle_backend(), "kitty", "sixel -> kitty")
  local kitty_id = st.kitty_id
  t.check(kitty_id ~= nil, "kitty backend allocated id")
  t.check(table.concat(emitted):find(ESC .. "_Ga=T,f=100", 1, true) ~= nil, "kitty payload emitted")

  emitted = {}
  t.eq(panel.cycle_backend(), "iterm2", "kitty -> iterm2")
  t.check(
    table.concat(emitted):find(images.encode_kitty_delete(kitty_id), 1, true) ~= nil,
    "leaving kitty emits delete"
  )
  t.check(table.concat(emitted):find(ESC .. "]1337;File=", 1, true) ~= nil, "iterm2 payload emitted")

  t.eq(panel.cycle_backend(), "octant", "iterm2 -> octant")
  local marks = vim.api.nvim_buf_get_extmarks(st.buf, panel._ns, 0, -1, { details = true })
  t.eq(#marks, 1, "octant renders TrueColor virt_lines extmark")
  t.check(#marks[1][4].virt_lines >= 4, "octant virt_lines fill panel rows")

  -- Toggle theme & cycle views
  t.eq(panel.toggle_theme(), "light", "dark -> light")
  t.eq(panel.cycle_view(), "visualizer", "tall -> visualizer")
  t.eq(panel.cycle_view(), "eventlog", "visualizer -> eventlog")

  -- Verify buffer-local keybindings exist and `q` closes cleanly
  local maps = vim.api.nvim_buf_get_keymap(st.buf, "n")
  local has_key = {}
  for _, m in ipairs(maps) do
    has_key[m.lhs] = true
  end
  for _, k in ipairs({ "j", "k", "g", "t", "v", "q", "G", "gg" }) do
    t.check(has_key[k], "keymap registered for " .. k)
  end

  -- Switch back to kitty and verify close emits delete
  panel.cycle_backend() -- octant -> sixel
  panel.cycle_backend() -- sixel -> kitty
  local final_kid = st.kitty_id
  emitted = {}
  panel.close()
  t.eq(panel.state(), nil, "panel state cleared on close")
  t.check(
    table.concat(emitted):find(images.encode_kitty_delete(final_kid), 1, true) ~= nil,
    "panel close deletes active Kitty placement"
  )

  images.set_writer(nil)
end)

t.case("Retina HiDPI cell-size auto-detection scales Sixel ÷2 while preserving Kitty/iTerm2 resolution", function()
  local cw, ch = images.parse_tmux_cell_size("14 34\n")
  t.eq(cw, 14, "parsed tmux client_cell_width")
  t.eq(ch, 34, "parsed tmux client_cell_height")

  -- Retina 14x34 -> Sixel gets 7x17 logical points, Kitty & iTerm2 preserve full 14x34!
  local sixel_sz = images.detect_cell_size("sixel", { tmux_output = "14 34\n" })
  t.eq(sixel_sz.hidpi, 2, "Retina detected when cell_h >= 26")
  t.eq(sixel_sz.cell_w, 7, "sixel logical cell width = 14 / 2")
  t.eq(sixel_sz.cell_h, 17, "sixel logical cell height = 34 / 2")
  t.eq(sixel_sz.source, "tmux", "source tracked as tmux")

  local kitty_sz = images.detect_cell_size("kitty", { tmux_output = "14 34\n" })
  t.eq(kitty_sz.hidpi, 2, "Retina flagged on kitty")
  t.eq(kitty_sz.cell_w, 14, "kitty preserves full physical width")
  t.eq(kitty_sz.cell_h, 34, "kitty preserves full physical height")

  local iterm_sz = images.detect_cell_size("iterm2", { tmux_output = "14 34\n" })
  t.eq(iterm_sz.cell_w, 14, "iterm2 preserves full physical width")
  t.eq(iterm_sz.cell_h, 34, "iterm2 preserves full physical height")

  -- Non-Retina 9x18 stays 1x across all backends.
  local std_sz = images.scale_cell_size(9, 18, "sixel")
  t.eq(std_sz.hidpi, 1, "standard DPI is 1x")
  t.eq(std_sz.cell_w, 9, "standard width unchanged")
  t.eq(std_sz.cell_h, 18, "standard height unchanged")

  -- Stale SSH TIOCGWINSZ ypixel guard (e.g. 14x99 clamped before Retina scaling).
  local guarded = images.scale_cell_size(14, 99, "sixel")
  t.eq(guarded.hidpi, 2, "guarded Retina height triggers 2x")
  t.check(guarded.cell_h >= 12 and guarded.cell_h <= 20, "guarded sixel height is sane")
end)

t.case("DEC Synchronized Output wraps terminal emissions by default and respects sync_output=false", function()
  local prev = state.opts.sync_output
  state.opts.sync_output = nil
  t.eq(images.sync_output_enabled(), true, "sync_output defaults to true")

  local framed = images.place_escape(3, 5, "PAYLOAD")
  t.check(framed:sub(1, #images.SYNC_BEGIN) == images.SYNC_BEGIN, "starts with CSI ? 2026 h")
  t.check(framed:sub(-#images.SYNC_END) == images.SYNC_END, "ends with CSI ? 2026 l")
  t.check(framed:find(ESC .. "[s" .. ESC .. "[3;5HPAYLOAD" .. ESC .. "[u", 1, true) ~= nil, "contains CUP framing")
  -- Idempotent: wrapping an already-wrapped payload does not double-wrap.
  t.eq(images.wrap_sync_output(framed), framed, "wrap_sync_output does not double-wrap")

  -- Explicit opt-out per call and globally.
  local plain = images.place_escape(3, 5, "PAYLOAD", { sync_output = false })
  t.check(plain:find(images.SYNC_BEGIN, 1, true) == nil, "per-call sync_output=false omits 2026h")
  state.opts.sync_output = false
  local global_plain = images.place_escape(3, 5, "PAYLOAD")
  t.check(global_plain:find(images.SYNC_BEGIN, 1, true) == nil, "state.opts.sync_output=false omits 2026h")

  state.opts.sync_output = prev
end)

t.case("inline virt_lines clipping crops both partially scrolled-off top and bottom blocks", function()
  local buf = vim.api.nvim_create_buf(false, true)
  local lines = {}
  for i = 1, 30 do
    lines[i] = ("let x%02d = %d"):format(i, i)
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local win = vim.api.nvim_open_win(buf, true, { split = "below", height = 10 })
  vim.wo[win].number = true
  vim.wo[win].wrap = false

  local ns = vim.api.nvim_create_namespace("ct_test_inline_clip")
  local vlines = {}
  for r = 1, 5 do
    vlines[r] = { { " ", "Normal" } }
  end
  vim.api.nvim_buf_set_extmark(buf, ns, 4, 0, {
    virt_lines = vlines,
    virt_lines_above = false,
  })

  -- Case 1: Partially scrolled off the TOP (line 5 off-screen, 2 of 5 virt_lines visible above line 6).
  vim.api.nvim_win_call(win, function()
    vim.fn.winrestview({ topline = 6, topfill = 2, lnum = 6 })
  end)
  vim.cmd("redraw")
  local top_clip = images.compute_inline_clip(win, buf, 5, 5, { backend = "sixel", cell_px_w = 14, cell_px_h = 34 })
  t.check(top_clip ~= nil, "partially visible top block is NOT culled")
  t.eq(top_clip.crop_top_rows, 3, "top 3 rows cropped off")
  t.eq(top_clip.vis_rows, 2, "bottom 2 rows remain visible at window top")
  t.eq(top_clip.crop_bottom_rows, 0, "no bottom rows cropped")
  t.eq(top_clip.cell_w, 7, "Retina sixel logical width applied")
  t.eq(top_clip.cell_h, 17, "Retina sixel logical height applied")
  t.eq(top_clip.crop_top_px, 3 * 17, "crop_top_px = 3 * 17")
  t.eq(top_clip.crop_h_px, 2 * 17, "crop_h_px = 2 * 17")
  t.eq(top_clip.screen_row, top_clip.win_top, "top-clipped block pins to window top")

  -- Case 2: Partially scrolled off the BOTTOM (height=7, lines 1..5 occupy rows 1..5 -> only 2 of 5 virt_lines fit).
  vim.api.nvim_win_set_height(win, 7)
  vim.api.nvim_win_call(win, function()
    vim.fn.winrestview({ topline = 1, topfill = 0, lnum = 5 })
  end)
  vim.cmd("redraw")
  local bot_clip = images.compute_inline_clip(win, buf, 5, 5, { backend = "sixel", cell_px_w = 14, cell_px_h = 34 })
  t.check(bot_clip ~= nil, "partially visible bottom block is NOT culled")
  t.eq(bot_clip.crop_top_rows, 0, "no top rows cropped")
  t.eq(bot_clip.vis_rows, 2, "only 2 of 5 virt_lines fit before win_bot")
  t.eq(bot_clip.crop_bottom_rows, 3, "bottom 3 rows cropped cleanly")
  t.eq(bot_clip.crop_h_px, 2 * 17, "bottom crop_h_px = 2 * 17")

  vim.api.nvim_win_close(win, true)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

t.case("floating popup collision hides Sixel/iTerm2 and restores cleanly on WinClosed", function()
  local emitted = {}
  images.set_writer(function(bytes)
    emitted[#emitted + 1] = bytes
  end)

  local st = panel.open("tall", { backend = "sixel", use_renderer = false, width = 50 })
  local prect = images.window_rect(st.win)
  t.eq(st.hidden_by_float, false, "panel initially visible")

  -- Open an overlapping floating hover window right over the panel.
  local fbuf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(fbuf, 0, -1, false, { " Hover popup ", " covers sixel " })
  local fwin = vim.api.nvim_open_win(fbuf, false, {
    relative = "editor",
    row = prect.row,
    col = prect.col,
    width = 24,
    height = 3,
    style = "minimal",
    border = "rounded",
  })
  t.check(images.has_overlapping_float(prect), "overlapping float detected")
  images.handle_float_change()
  t.eq(st.hidden_by_float, true, "panel auto-hidden under overlapping float")

  emitted = {}
  panel.render(false)
  t.eq(#emitted, 0, "sixel emission suppressed while overlapped by float")

  -- Close float -> WinClosed restores panel cleanly!
  vim.api.nvim_win_close(fwin, true)
  t.sleep(60)
  t.eq(st.hidden_by_float, false, "panel restored after float closes")
  t.check(table.concat(emitted):find(ESC .. "P9;0q", 1, true) ~= nil, "sixel repainted after float closes")

  pcall(vim.api.nvim_buf_delete, fbuf, { force = true })
  panel.close()
  images.set_writer(nil)
end)

t.case("60ms debounced resize coalesces bursts into one repaint", function()
  -- Drain any pending timers from prior window closes first.
  t.sleep(80)
  local orig_refresh = images.refresh_window
  local calls = 0
  images.refresh_window = function()
    calls = calls + 1
  end
  images.schedule_resize_repaint(40)
  images.schedule_resize_repaint(40)
  images.schedule_resize_repaint(40)
  t.eq(calls, 0, "repaint not fired synchronously during resize burst")
  t.wait_for(function()
    return calls > 0
  end, 500, "debounced resize repaint")
  t.sleep(60)
  t.eq(calls, #vim.api.nvim_list_wins(), "burst coalesced into a single pass over live windows")
  images.refresh_window = orig_refresh
end)

t.case("optional persistent native frame host pipes RENDER requests and decodes OK responses", function()
  local emitted = {}
  local received = nil
  images.set_writer(function(bytes)
    emitted[#emitted + 1] = bytes
  end)

  -- Portable Python 3 mock implementing the ct-gfx-host stdin/stdout line protocol.
  local mock_script = vim.fn.tempname() .. "_host.py"
  local f = assert(io.open(mock_script, "wb"))
  f:write([[
import base64, sys
for line in sys.stdin:
    s = line.strip()
    if s == "QUIT":
        break
    parts = s.split()
    if len(parts) >= 12 and parts[0] == "RENDER":
        bid, kind, row, col, sync = parts[1], parts[2], parts[10], parts[11], parts[12]
        pre = "\x1b[?2026h" if sync == "1" else ""
        post = "\x1b[?2026l" if sync == "1" else ""
        payload = f"{pre}\x1b[s\x1b[{row};{col}H\x1bP9;0qMOCK:{kind}\x1b\\\x1b[u{post}"
        b64 = base64.b64encode(payload.encode()).decode()
        sys.stdout.write(f"OK {bid} 420 {len(payload)} {b64}\n")
        sys.stdout.flush()
]])
  f:close()

  local sent = images.render_via_host({
    host_cmd = { "python3", mock_script },
    id = "b1",
    kind = "vivafolio",
    tick = 7,
    px_w = 280,
    px_h = 85,
    crop_top_px = 0,
    crop_h_px = 85,
    backend = "sixel",
    screen_row = 4,
    screen_col = 10,
    sync_output = true,
    on_frame = function(info)
      received = info
    end,
  })
  t.eq(sent, true, "render_via_host dispatched request")
  t.wait_for(function()
    return received ~= nil
  end, 2000, "native frame host response")

  t.check(received ~= nil, "host responded with decoded frame")
  t.eq(received.id, "b1", "frame id matches")
  t.eq(received.enc_us, 420, "enc_us parsed")
  local out = table.concat(emitted)
  t.check(out:find(images.SYNC_BEGIN, 1, true) ~= nil, "host frame wrapped in sync output")
  t.check(out:find("MOCK:vivafolio", 1, true) ~= nil, "host rendered requested kind")
  local st = images.host_status()
  t.eq(st.running, true, "host stays persistent across frames")
  t.check(st.frames_rendered >= 1, "host frame counter incremented")

  images.stop_host()
  t.eq(images.host_status().running, false, "stop_host tears down subprocess cleanly")
  pcall(os.remove, mock_script)
  images.set_writer(nil)
end)

t.case("the renderer comes from the configuration, the environment or PATH only", function()
  local executable = vim.fn.executable
  local saved_opts, saved_env = state.opts, vim.env.CODETRACER_GRAPHICS_RENDERER
  local asked = {}
  state.opts = {}
  vim.env.CODETRACER_GRAPHICS_RENDERER = nil
  vim.fn.executable = function(name)
    asked[#asked + 1] = name
    return name:sub(1, 1) == "/" and 1 or 0
  end
  local ok, found = pcall(images.find_renderer)
  vim.fn.executable = executable
  state.opts, vim.env.CODETRACER_GRAPHICS_RENDERER = saved_opts, saved_env
  t.eq(ok, true, "find_renderer returned")
  t.eq(found, nil, "no built-in absolute path is accepted")
  t.eq(table.concat(asked, " "), "ct-md-tui ct-rich-render", "only names looked up on PATH")
end)

t.case("the tall view asks the renderer for its own demo page", function()
  local filereadable, system, saved_opts = vim.fn.filereadable, vim.fn.system, state.opts
  local ran = {}
  state.opts = { graphics_renderer = vim.v.progpath }
  -- Every file "exists", so a page found at a fixed path would be used.
  vim.fn.filereadable = function()
    return 1
  end
  vim.fn.system = function(cmd)
    ran[#ran + 1] = cmd
    return ""
  end
  local ok, err = pcall(function()
    images.render_source({ view = "tall" }, { theme = "dark", px_width = 401 })
    panel.open("tall", { backend = "sixel", width = 50 })
  end)
  pcall(panel.close)
  vim.fn.filereadable, vim.fn.system, state.opts = filereadable, system, saved_opts
  t.check(ok, "rendered: " .. tostring(err))
  t.check(#ran >= 2, "the renderer ran for the source and for the panel")
  for _, cmd in ipairs(ran) do
    t.eq(cmd[2], "--html-demo", "page argument")
  end
end)

t.run()
