--- Custom test-drive graphics panel (`:CodeTracerGraphics [path|tall|visualizer|eventlog]`).
---
--- Opens a vertical split panel displaying tall graphical content (HTML,
--- Markdown, Org, PNG, or built-in views) using CodeTracer's multi-backend
--- graphics engine (`sixel`, `kitty`, `iterm2`, `octant`), with pixel-accurate
--- tall viewport scrolling, proportional scrollbar indicator, live backend
--- cycling, Dark/Light theme toggling, and clean teardown.
local images = require("codetracer.images")
local state = require("codetracer.state")
local UV = vim.uv or vim.loop

local M = {}

M.VIEWS = { "tall", "visualizer", "eventlog" }
M.BACKENDS = { "sixel", "kitty", "iterm2", "octant" }
M.DEFAULT_DEMO = "/tmp/ct-demos/tall-graphical-demo.html"
M.RESIZE_DEBOUNCE_MS = 60

M._ns = vim.api.nvim_create_namespace("codetracer.graphics_panel")
M._panel = nil

local function next_in_cycle(list, current)
  for i, v in ipairs(list) do
    if v == current then
      return list[(i % #list) + 1]
    end
  end
  return list[1]
end

local function scrollbar_glyphs(clip, slots)
  slots = math.max(4, slots or 10)
  local bar = {}
  local thumb_len = math.max(1, math.min(slots, math.floor((slots * clip.view_h / clip.total_h) + 0.5)))
  local max_top = math.max(0, slots - thumb_len)
  local thumb_top = clip.max_scroll_px <= 0 and 0 or math.floor((max_top * clip.scroll_px / clip.max_scroll_px) + 0.5)
  for i = 0, slots - 1 do
    if i >= thumb_top and i < thumb_top + thumb_len then
      bar[#bar + 1] = "█"
    else
      bar[#bar + 1] = "░"
    end
  end
  return table.concat(bar)
end

local function style_window(win)
  local wo = vim.wo[win]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.wrap = false
  wo.list = false
  wo.cursorline = false
  wo.spell = false
  wo.colorcolumn = ""
  wo.statuscolumn = ""
end

local function resolve_initial_backend(opts)
  if opts and opts.backend then
    return opts.backend
  end
  local configured = state.opts and state.opts.images_backend
  if configured == "sixel" or configured == "kitty" or configured == "iterm2" or configured == "octant" then
    return configured
  end
  local detected = images.detect_backend(vim.env, false)
  if detected == "image.nvim" or detected == nil then
    return "sixel"
  end
  return detected
end

local function build_source(panel)
  if panel.file_path then
    if panel.file_path:lower():match("%.png$") then
      return { png_path = panel.file_path }
    end
    return { file = panel.file_path }
  end
  if panel.view == "tall" and panel.use_renderer ~= false and vim.fn.filereadable(M.DEFAULT_DEMO) == 1 then
    return { file = M.DEFAULT_DEMO, view = "tall" }
  end
  return { view = panel.view }
end

local function clear_kitty(panel)
  if panel and panel.kitty_id then
    images.write_escape(images.encode_kitty_delete(panel.kitty_id))
    panel.kitty_id = nil
  end
end

local function resolve_panel_cell_size(panel, refresh)
  if panel.explicit_cell_w and panel.explicit_cell_h then
    local scaled = images.scale_cell_size(panel.explicit_cell_w, panel.explicit_cell_h, panel.backend)
    panel.cell_px_w = scaled.cell_w
    panel.cell_px_h = scaled.cell_h
    panel.hidpi = scaled.hidpi
    return scaled.cell_w, scaled.cell_h
  end
  local detected = images.detect_cell_size(panel.backend, { refresh = refresh })
  panel.cell_px_w = detected.cell_w
  panel.cell_px_h = detected.cell_h
  panel.hidpi = detected.hidpi
  return detected.cell_w, detected.cell_h
end

local function stop_panel_resize_timer(panel)
  if panel and panel.resize_timer then
    pcall(function()
      panel.resize_timer:stop()
      panel.resize_timer:close()
    end)
    panel.resize_timer = nil
  end
end

local function schedule_panel_resize(panel, delay_ms)
  if panel == nil then
    return
  end
  local delay = delay_ms or (state.opts and state.opts.graphics_resize_debounce_ms) or M.RESIZE_DEBOUNCE_MS
  if panel.resize_timer == nil then
    panel.resize_timer = UV.new_timer()
  else
    pcall(panel.resize_timer.stop, panel.resize_timer)
  end
  panel.resize_timer:start(
    delay,
    0,
    vim.schedule_wrap(function()
      if M._panel == panel and panel.win and vim.api.nvim_win_is_valid(panel.win) then
        resolve_panel_cell_size(panel, true)
        if #vim.api.nvim_list_uis() > 0 then
          pcall(vim.cmd, "redraw!")
        end
        M.render(true)
      end
    end)
  )
end

--- Return the active graphics panel state table, or nil when closed.
function M.state()
  return M._panel
end

--- Render the current viewport slice of the graphics panel.
function M.render(force_rerender)
  local panel = M._panel
  if panel == nil or panel.buf == nil or not vim.api.nvim_buf_is_valid(panel.buf) then
    return nil
  end
  if panel.win == nil or not vim.api.nvim_win_is_valid(panel.win) then
    return nil
  end

  local cell_w, cell_h = resolve_panel_cell_size(panel, false)
  local rect = images.window_rect(panel.win)
  local cols = math.max(10, rect.width)
  local rows = math.max(4, rect.height)
  local px_w = cols * cell_w
  local view_h = rows * cell_h

  local use_host = panel.host_kind ~= nil and images.resolve_host_cmd({ host_cmd = panel.host_cmd }) ~= nil

  if not use_host and (force_rerender or panel.rendered == nil or panel.rendered_w ~= px_w) then
    local src = build_source(panel)
    panel.rendered = images.render_source(src, {
      px_width = px_w,
      px_height = math.max(view_h * 3, 720),
      theme = panel.theme,
      use_renderer = panel.use_renderer,
    })
    panel.rendered_w = px_w
    panel.total_h = panel.rendered.height or (view_h * 3)
  elseif use_host then
    panel.total_h = math.max(view_h, panel.total_h or view_h)
  end

  local clip = images.clip_viewport(panel.total_h, view_h, panel.scroll_px, rows)
  panel.scroll_px = clip.scroll_px
  panel.view_h = view_h
  panel.clip = clip

  -- Update winbar & statusline with live status and proportional scrollbar indicator.
  -- Escape `%` as `%%` for Neovim statusline/winbar evaluation.
  local label = (panel.file_path and vim.fn.fnamemodify(panel.file_path, ":t") or panel.view):gsub("%%", "%%%%")
  local bar = scrollbar_glyphs(clip, 10)
  local winbar = (" CodeTracer Graphics | %s | %s | %s | %d/%dpx (%d%%%%) [%s]"):format(
    label,
    panel.backend,
    panel.theme,
    clip.scroll_px,
    clip.total_h,
    clip.pct,
    bar
  )
  local status = " j/k scroll · C-d/C-u page · gg/G top/bot · g backend · t theme · v view · q quit "
  vim.wo[panel.win].winbar = winbar
  vim.wo[panel.win].statusline = status

  -- Re-read window rect after setting winbar so screen_row accounts for it.
  rect = images.window_rect(panel.win)
  vim.api.nvim_buf_clear_namespace(panel.buf, M._ns, 0, -1)

  if panel.backend ~= "kitty" then
    clear_kitty(panel)
  end

  -- Keep buffer clean with a single empty anchor line so extmarks or escape
  -- sequences own the entire viewport without stray text bleeding over pixels.
  vim.bo[panel.buf].modifiable = true
  vim.api.nvim_buf_set_lines(panel.buf, 0, -1, false, { "" })
  vim.bo[panel.buf].modifiable = false

  local target_rect = {
    row = rect.row,
    col = rect.col,
    width = cols,
    height = rows,
  }
  if (panel.backend == "sixel" or panel.backend == "iterm2") and images.has_overlapping_float(target_rect) then
    panel.hidden_by_float = true
    panel.last_result = { backend = panel.backend, hidden_by_float = true }
    return panel.last_result
  end
  panel.hidden_by_float = false

  if use_host then
    panel.tick = (panel.tick or 0) + 1
    images.render_via_host({
      id = "graphics-panel",
      kind = panel.host_kind,
      tick = panel.tick,
      px_w = px_w,
      px_h = view_h,
      crop_top_px = 0,
      crop_h_px = view_h,
      backend = panel.backend,
      screen_row = rect.row,
      screen_col = rect.col,
      sync_output = panel.sync_output,
      host_cmd = panel.host_cmd,
      rect = target_rect,
    })
    panel.last_result = { backend = panel.backend, host = true }
    return panel.last_result
  end

  local res = images.emit_graphic(panel.backend, panel.rendered, {
    cols = cols,
    rows = rows,
    scroll_px = clip.scroll_px,
    view_h = view_h,
    screen_row = rect.row,
    screen_col = rect.col,
    kitty_id = panel.kitty_id,
    cell_px_w = cell_w,
    cell_px_h = cell_h,
    already_scaled = true,
    sync_output = panel.sync_output,
  })
  panel.last_result = res

  if panel.backend == "octant" and res and res.virt_lines then
    panel.extmark_id = vim.api.nvim_buf_set_extmark(panel.buf, M._ns, 0, 0, {
      virt_lines = res.virt_lines,
      virt_lines_above = false,
    })
  elseif panel.backend == "kitty" and res then
    panel.kitty_id = res.kitty_id
  end
  return res
end

--- Scroll the tall viewport by `delta_px` pixels (clamped to `[0, max_scroll_px]`).
function M.scroll_by(delta_px)
  local panel = M._panel
  if panel == nil then
    return
  end
  panel.scroll_px = (panel.scroll_px or 0) + math.floor(delta_px or 0)
  M.render(false)
end

--- Scroll the tall viewport directly to `offset_px` pixels.
function M.scroll_to(offset_px)
  local panel = M._panel
  if panel == nil then
    return
  end
  panel.scroll_px = math.floor(offset_px or 0)
  M.render(false)
end

--- Cycle graphics backend live: sixel → kitty → iterm2 → octant.
function M.cycle_backend()
  local panel = M._panel
  if panel == nil then
    return nil
  end
  clear_kitty(panel)
  panel.backend = next_in_cycle(M.BACKENDS, panel.backend)
  M.render(false)
  return panel.backend
end

--- Toggle Dark / Light theme and re-render.
function M.toggle_theme()
  local panel = M._panel
  if panel == nil then
    return nil
  end
  panel.theme = panel.theme == "dark" and "light" or "dark"
  M.render(true)
  return panel.theme
end

--- Cycle built-in view: tall → visualizer → eventlog.
function M.cycle_view()
  local panel = M._panel
  if panel == nil then
    return nil
  end
  panel.file_path = nil
  panel.view = next_in_cycle(M.VIEWS, panel.view)
  panel.scroll_px = 0
  M.render(true)
  return panel.view
end

--- Close the custom graphics panel and clean up all active graphics placements.
function M.close()
  local panel = M._panel
  if panel == nil then
    return
  end
  M._panel = nil
  stop_panel_resize_timer(panel)
  images.unregister_float_listener("graphics_panel")
  clear_kitty(panel)
  if panel.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, panel.augroup)
  end
  if panel.win and vim.api.nvim_win_is_valid(panel.win) then
    if #vim.api.nvim_list_wins() > 1 then
      pcall(vim.api.nvim_win_close, panel.win, true)
    end
  end
  if panel.buf and vim.api.nvim_buf_is_valid(panel.buf) then
    vim.api.nvim_buf_clear_namespace(panel.buf, M._ns, 0, -1)
    pcall(vim.api.nvim_buf_delete, panel.buf, { force = true })
  end
end

local function install_keymaps(buf)
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  local step = function()
    local p = M._panel
    return (p and p.cell_px_h or 16) * 4
  end
  local page = function()
    local p = M._panel
    return math.max(128, math.floor((p and p.view_h or 320) * 0.8))
  end

  map("j", function()
    M.scroll_by(step())
  end, "codetracer graphics: scroll down")
  map("<Down>", function()
    M.scroll_by(step())
  end, "codetracer graphics: scroll down")
  map("k", function()
    M.scroll_by(-step())
  end, "codetracer graphics: scroll up")
  map("<Up>", function()
    M.scroll_by(-step())
  end, "codetracer graphics: scroll up")
  map("<C-d>", function()
    M.scroll_by(page())
  end, "codetracer graphics: page down")
  map("<PageDown>", function()
    M.scroll_by(page())
  end, "codetracer graphics: page down")
  map("<C-u>", function()
    M.scroll_by(-page())
  end, "codetracer graphics: page up")
  map("<PageUp>", function()
    M.scroll_by(-page())
  end, "codetracer graphics: page up")
  map("gg", function()
    M.scroll_to(0)
  end, "codetracer graphics: scroll to top")
  map("G", function()
    local p = M._panel
    if p then
      M.scroll_to(p.total_h or 0)
    end
  end, "codetracer graphics: scroll to bottom")
  map("g", function()
    M.cycle_backend()
  end, "codetracer graphics: cycle backend")
  map("t", function()
    M.toggle_theme()
  end, "codetracer graphics: toggle theme")
  map("v", function()
    M.cycle_view()
  end, "codetracer graphics: cycle view")
  map("q", function()
    M.close()
  end, "codetracer graphics: close panel")
end

--- Open `:CodeTracerGraphics [path|tall|visualizer|eventlog]` in a vertical split.
function M.open(arg, opts)
  opts = opts or {}
  if M._panel then
    M.close()
  end

  local view = "tall"
  local file_path = nil
  if type(arg) == "string" and arg ~= "" then
    if arg == "tall" or arg == "visualizer" or arg == "eventlog" then
      view = arg
    else
      file_path = vim.fn.fnamemodify(vim.fn.expand(arg), ":p")
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "codetracer-graphics"
  pcall(vim.api.nvim_buf_set_name, buf, "ct://graphics-panel")

  local parent_win = vim.api.nvim_get_current_win()
  local width = opts.width or math.max(36, math.floor(vim.o.columns * 0.45))
  local win = vim.api.nvim_open_win(buf, true, {
    split = "right",
    win = parent_win,
    width = width,
  })
  style_window(win)

  local augroup = vim.api.nvim_create_augroup("codetracer.graphics_panel", { clear = true })
  local backend = resolve_initial_backend(opts)
  M._panel = {
    buf = buf,
    win = win,
    view = view,
    file_path = file_path,
    theme = opts.theme or "dark",
    backend = backend,
    scroll_px = 0,
    total_h = 0,
    view_h = 0,
    explicit_cell_w = opts.cell_px_w,
    explicit_cell_h = opts.cell_px_h,
    cell_px_w = opts.cell_px_w or images.DEFAULT_CELL_W,
    cell_px_h = opts.cell_px_h or images.DEFAULT_CELL_H,
    sync_output = opts.sync_output,
    host_cmd = opts.host_cmd,
    host_kind = opts.host_kind,
    use_renderer = opts.use_renderer,
    hidden_by_float = false,
    resize_timer = nil,
    augroup = augroup,
  }
  resolve_panel_cell_size(M._panel, false)

  install_keymaps(buf)

  images.register_float_listener("graphics_panel", function(force_repaint)
    local p = M._panel
    if p == nil or p.win == nil or not vim.api.nvim_win_is_valid(p.win) then
      return nil
    end
    if p.backend ~= "sixel" and p.backend ~= "iterm2" then
      return nil
    end
    local r = images.window_rect(p.win)
    local overlapped = r ~= nil
      and images.has_overlapping_float({
        row = r.row,
        col = r.col,
        width = r.width,
        height = r.height,
      })
    if overlapped and not p.hidden_by_float then
      p.hidden_by_float = true
      return "hidden"
    elseif not overlapped and (p.hidden_by_float or force_repaint) then
      p.hidden_by_float = false
      M.render(false)
      return "restored"
    end
    return nil
  end)

  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = augroup,
    callback = function()
      if M._panel and M._panel.win and vim.api.nvim_win_is_valid(M._panel.win) then
        schedule_panel_resize(M._panel)
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinNew", {
    group = augroup,
    callback = function()
      vim.schedule(function()
        if #images.floating_windows() > 0 then
          images.handle_float_change()
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    callback = function(ev)
      if M._panel and tonumber(ev.match) == M._panel.win then
        M.close()
      else
        vim.defer_fn(function()
          images.handle_float_change()
        end, 30)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufHidden" }, {
    group = augroup,
    buffer = buf,
    callback = function()
      if M._panel and M._panel.buf == buf then
        clear_kitty(M._panel)
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup,
    callback = function()
      clear_kitty(M._panel)
    end,
  })

  M.render(true)
  return M._panel
end

--- Command completion for `:CodeTracerGraphics`.
function M.complete(arglead)
  local items = { "tall", "visualizer", "eventlog" }
  for _, f in ipairs(vim.fn.getcompletion(arglead or "", "file")) do
    items[#items + 1] = f
  end
  return vim.tbl_filter(function(item)
    return item:sub(1, #(arglead or "")) == (arglead or "")
  end, items)
end

return M
