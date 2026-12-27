local UrlHover = require "md-render.url_hover"
local async = require "md-render.async"

local M = {}

local _osc8_supported = nil

local function is_wezterm()
  return vim.env.TERM_PROGRAM == "WezTerm" or vim.env.WEZTERM_EXECUTABLE ~= nil
end

--- Check if the terminal supports OSC 8 hyperlinks
---@return boolean
function M.supports_osc8()
  if _osc8_supported ~= nil then return _osc8_supported end

  local term = vim.env.TERM_PROGRAM
  if term then
    local osc8_terminals = {
      ["iTerm.app"] = true,
      ["WezTerm"] = true,
      ["kitty"] = true,
      ["foot"] = true,
      ["contour"] = true,
      ["rio"] = true,
      ["alacritty"] = true,
      ["ghostty"] = true,
    }
    if osc8_terminals[term] then
      _osc8_supported = true
      return true
    end
  end

  -- VTE-based terminals (GNOME Terminal, etc.)
  if vim.env.VTE_VERSION then
    _osc8_supported = true
    return true
  end

  -- Windows Terminal
  if vim.env.WT_SESSION then
    _osc8_supported = true
    return true
  end

  -- Fallback: detect via terminal-specific env vars
  if vim.env.KITTY_WINDOW_ID or vim.env.GHOSTTY_RESOURCES_DIR or vim.env.WEZTERM_EXECUTABLE then
    _osc8_supported = true
    return true
  end

  _osc8_supported = false
  return false
end

function M.reset_osc8_cache()
  _osc8_supported = nil
end

-- Common info-string aliases that don't match a treesitter parser name directly.
-- nvim-treesitter "main" branch and bare Neovim register no defaults, so without
-- this table fenced blocks tagged ```sh / ```js / ... silently lose highlighting.
-- Users can add more via vim.treesitter.language.register() — that path is tried
-- first via vim.treesitter.language.get_lang().
local LANG_ALIASES = {
  sh = "bash",
  shell = "bash",
  shellscript = "bash",
  zsh = "bash",
  js = "javascript",
  jsx = "javascript",
  ts = "typescript",
  py = "python",
  rb = "ruby",
  rs = "rust",
  yml = "yaml",
  md = "markdown",
  ps1 = "powershell",
}

--- Resolve a fenced-block info string to a treesitter parser name.
---@param name string
---@return string
local function resolve_lang(name)
  local lower = name:lower()
  local registered = vim.treesitter.language.get_lang(lower)
  if registered and registered ~= lower then return registered end
  return LANG_ALIASES[lower] or lower
end

M._resolve_lang = resolve_lang
M._LANG_ALIASES = LANG_ALIASES

--- Apply treesitter syntax highlighting to code blocks
---@param buf integer
---@param ns integer
---@param content MdRender.Content
function M.apply_treesitter_highlights(buf, ns, content)
  for _, block in ipairs(content.code_blocks or {}) do
    local prefix_len = block.prefix_len or 0
    local code_lines
    if block.source_lines then
      -- Use original non-truncated lines for accurate treesitter parsing
      code_lines = block.source_lines
    else
      code_lines = {}
      for i = block.start_line, block.end_line do
        local line = content.lines[i + 1] or ""
        table.insert(code_lines, line:sub(prefix_len + 1))
      end
    end
    local code_text = table.concat(code_lines, "\n")

    local lang = resolve_lang(block.language)

    local ok, parser = pcall(vim.treesitter.get_string_parser, code_text, lang)
    if not ok or not parser then goto continue end

    local trees = parser:parse()
    if not trees or #trees == 0 then goto continue end

    local query = vim.treesitter.query.get(lang, "highlights")
    if not query then goto continue end

    for id, node in query:iter_captures(trees[1]:root(), code_text) do
      local name = query.captures[id]
      local sr, sc, er, ec = node:range()
      local buf_sr = block.start_line + sr
      local buf_sc = sc + prefix_len
      local buf_er = block.start_line + er
      local buf_ec = ec + prefix_len

      -- Clamp to actual line lengths to handle truncated lines correctly.
      local start_line_text = content.lines[buf_sr + 1]
      if start_line_text and buf_sc > #start_line_text then
        if buf_sr == buf_er then goto skip_capture end
        buf_sr = buf_sr + 1
        buf_sc = prefix_len
      end

      local end_line_text = content.lines[buf_er + 1]
      if end_line_text and buf_ec > #end_line_text then buf_ec = #end_line_text end

      pcall(vim.api.nvim_buf_set_extmark, buf, ns, buf_sr, buf_sc, {
        end_row = buf_er,
        end_col = buf_ec,
        hl_group = "@" .. name .. "." .. lang,
        priority = 4200,
      })
      ::skip_capture::
    end

    ::continue::
  end
end

--- Apply highlights, link extmarks, and optional title extmark to a buffer
---@param buf integer
---@param ns integer
---@param content MdRender.Content
---@param opts? { title_url?: string }
function M.apply_content_to_buffer(buf, ns, content, opts)
  opts = opts or {}
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, content.lines)
  -- Clear 'modified' synchronously so callers (toggle/split render bufs
  -- with buftype=acwrite, telescope/snacks previewers, etc.) don't have
  -- a window where :qa would see the buffer as dirty before any
  -- TextChanged-based reset has a chance to fire.
  vim.bo[buf].modified = false

  for _, hl_info in ipairs(content.highlights) do
    local line_text = content.lines[hl_info.line + 1]
    if line_text then
      for _, group in ipairs(hl_info.groups) do
        local end_col = group.end_col
        if end_col == -1 or end_col > #line_text then end_col = #line_text end
        local extmark_opts = {
          end_col = end_col,
          hl_group = group.hl,
        }
        if group.hl_eol then extmark_opts.hl_eol = true end
        vim.api.nvim_buf_set_extmark(buf, ns, hl_info.line, group.col, extmark_opts)
      end
    end
  end

  for _, link in ipairs(content.link_metadata) do
    local line_text = content.lines[link.line + 1]
    if line_text then
      local col_start = link.col_start
      local col_end = link.col_end
      if col_start > #line_text then goto next_link end
      if col_end > #line_text then col_end = #line_text end
      local hl
      if link.url:match "^#" then
        hl = "MdRenderLinkAnchor"
      elseif link.url:match "^obsidian://" then
        hl = "MdRenderLinkObsidian"
      else
        hl = "Underlined"
      end
      vim.api.nvim_buf_set_extmark(buf, ns, link.line, col_start, {
        end_col = col_end,
        hl_group = hl,
        url = link.url,
      })
    end
    ::next_link::
  end

  if opts.title_url and content.title_line and content.title_text then
    vim.api.nvim_buf_set_extmark(buf, ns, content.title_line, 0, {
      end_col = #content.title_text,
      url = opts.title_url,
    })
  end

  M.apply_treesitter_highlights(buf, ns, content)
end

--- Separator placed between footer segments.  Two spaces rather than a
--- punctuation glyph: East Asian ambiguous-width characters (·, │, ...) are
--- rendered at different widths depending on the terminal, which would make
--- the fit calculation in `build_footer_chunks` unreliable.
local FOOTER_SEP = "  "

--- Progress bar drawn from box-drawing pieces: a heavy line for the part
--- already scrolled past, a light line for the rest.  The light half is the
--- same glyph the "rounded" border is made of, so the unfilled part reads as
--- a continuation of the bottom border rather than as a separate widget, and
--- `BAR_HALF` (heavy left, light right) keeps the line unbroken where the two
--- meet — which also buys half-cell resolution.
local BAR_FULL = "━"
local BAR_HALF = "╾"
local BAR_EMPTY = "─"
local BAR_CELLS = 10
--- Narrowest bar still worth drawing; below this the bar is dropped instead.
local BAR_MIN_CELLS = 4

--- Render `ratio` (0.0-1.0) as a `cells`-wide bar.
---@param ratio number
---@param cells integer
---@return table[] chunks
local function progress_bar(ratio, cells)
  local halves = math.max(0, math.min(math.floor(ratio * cells * 2 + 0.5), cells * 2))
  local full = math.floor(halves / 2)
  local half = halves % 2
  local filled = string.rep(BAR_FULL, full) .. (half == 1 and BAR_HALF or "")
  local empty = string.rep(BAR_EMPTY, cells - full - half)

  local chunks = {}
  if filled ~= "" then table.insert(chunks, { filled, "MdRenderFooterBar" }) end
  if empty ~= "" then table.insert(chunks, { empty, "MdRenderFooterBarEmpty" }) end
  return chunks
end

--- Build the chunk list for a floating window's footer.
---
--- Floats can't rely on a statusline: Neovim only draws one inside a float
--- when 'laststatus' is 1 or 2, and with 'laststatus' = 3 (what lualine's
--- `globalstatus` sets) a float's window-local 'statusline' is used for the
--- global bar at the bottom of the screen instead — so the info would not
--- only be invisible, it would overwrite the user's statusline.  The border
--- footer is drawn unconditionally and costs no content row, so status info
--- goes there.
---
--- The layout is `<name>  <line>/<total>  <bar>`.  When it doesn't fit
--- `width` the bar shrinks first, then segments are dropped from the right
--- (bar, then position, then name).
---@param info { name?: string, line?: integer, total?: integer }
---@param width integer inner width of the float
---@return table[] chunks  {text, hl_group} pairs for `footer`
function M.build_footer_chunks(info, width)
  local name = (info.name and info.name ~= "") and info.name or nil
  local line, total
  if info.line and info.total and info.total > 0 then
    total = info.total
    line = math.max(1, math.min(info.line, total))
  end

  --- Segments, each a chunk list of its own (the bar needs two chunks).
  ---@param bar_cells integer  0 omits the bar
  ---@param drop integer  how many trailing segments to leave out
  local function segments_for(bar_cells, drop)
    local segments = {}
    if name then table.insert(segments, { { name, "MdRenderFooterName" } }) end
    if line then
      -- Right-align the line number to the width of `total`.  Unpadded, the
      -- footer would grow as the cursor crosses a power of ten, shifting the
      -- file name and resizing the bar while you scroll.
      local position = string.format("%" .. #tostring(total) .. "d/%d", line, total)
      table.insert(segments, { { position, "MdRenderFooter" } })
      if bar_cells > 0 then table.insert(segments, progress_bar(line / total, bar_cells)) end
    end
    for _ = 1, drop do
      table.remove(segments)
    end
    return segments
  end

  local bar_cells = BAR_CELLS
  local drop = 0
  while true do
    local segments = segments_for(bar_cells, drop)
    if #segments == 0 then return {} end

    local chunks = { { " ", "MdRenderFooter" } }
    -- One padding space on each side of the text.
    local text_width = 2
    for i, segment in ipairs(segments) do
      if i > 1 then
        table.insert(chunks, { FOOTER_SEP, "MdRenderFooter" })
        text_width = text_width + vim.api.nvim_strwidth(FOOTER_SEP)
      end
      for _, chunk in ipairs(segment) do
        table.insert(chunks, chunk)
        text_width = text_width + vim.api.nvim_strwidth(chunk[1])
      end
    end
    if text_width <= width then
      table.insert(chunks, { " ", "MdRenderFooter" })
      return chunks
    end

    if bar_cells > BAR_MIN_CELLS then
      bar_cells = bar_cells - 1
    elseif bar_cells > 0 then
      bar_cells = 0
    else
      drop = drop + 1
    end
  end
end

--- Apply a footer to a floating window.  No-op for dead or non-floating
--- windows, so callers can share code with the tab/split presentations.
---@param win integer
---@param chunks table[] chunk list from |build_footer_chunks|
---@param pos? "left"|"center"|"right" defaults to "right"
function M.set_float_footer(win, chunks, pos)
  if not win or not vim.api.nvim_win_is_valid(win) then return end
  local config = vim.api.nvim_win_get_config(win)
  if config.relative == "" then return end
  -- Partial configs are merged for floats, so size/position/title survive.
  pcall(vim.api.nvim_win_set_config, win, {
    footer = #chunks > 0 and chunks or "",
    footer_pos = #chunks > 0 and (pos or "right") or nil,
  })
end

--- Calculate window size and position, open the floating window
---@param buf integer
---@param content MdRender.Content
---@param float_win MdRender.FloatWin
---@param opts? { title?: string, position?: "mouse"|"center", enter?: boolean, footer?: table[] }
---@return integer win
function M.open_float_window(buf, content, float_win, opts)
  opts = opts or {}
  local title = opts.title or " Markdown "
  local position = opts.position or "mouse"
  local enter = opts.enter or false

  local width = 0
  for _, line in ipairs(content.lines) do
    width = math.max(width, vim.api.nvim_strwidth(line))
  end
  width = math.min(width + 2, math.floor(vim.o.columns * 0.8))
  local height = math.min(#content.lines, math.floor(vim.o.lines * 0.8))

  local row, col
  if position == "center" then
    row = math.floor((vim.o.lines - height) / 2) - 1
    col = math.floor((vim.o.columns - width) / 2)
  else
    local mouse_pos = vim.fn.getmousepos()
    row = mouse_pos.screenrow
    col = mouse_pos.screencol
  end

  local total_height = height + 2
  local max_row = vim.o.lines - vim.o.cmdheight - 1

  if row + total_height > max_row then row = math.max(0, max_row - total_height) end
  if col + width > vim.o.columns then col = math.max(0, vim.o.columns - width) end

  local win = vim.api.nvim_open_win(buf, enter, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "center",
    footer = opts.footer,
    footer_pos = opts.footer and "right" or nil,
  })

  float_win:setup(win, { auto_close = not enter })

  vim.api.nvim_set_option_value("wrap", true, { win = win })
  vim.api.nvim_set_option_value("cursorline", true, { win = win })
  -- Deliberately no window-local 'statusline' here: see the comment on
  -- `build_footer_chunks`.  With 'laststatus' = 3 it would blank out the
  -- global statusline while the float is focused.
  vim.api.nvim_buf_set_option(buf, "modifiable", false)
  vim.api.nvim_buf_set_option(buf, "bufhidden", "wipe")

  return win
end

--- Set up keymaps and mouse click handlers for the floating window.
--- When `opts.close_keys` is an empty list and `close_handle` is nil, no
--- close behavior is installed — useful for toggle-mode render buffers
--- that should not close themselves.
---@param buf integer
---@param ns integer
---@param win integer
---@param content MdRender.Content
---@param close_handle MdRender.FloatWin|MdRender.TabWin|nil
---@param opts? { close_line_idx?: integer, close_keys?: string[], on_fold_toggle?: fun(source_line: integer, collapsed: boolean), on_expand_toggle?: fun(block_id: integer, expanded: boolean), get_content?: fun(): MdRender.Content }
function M.setup_float_keymaps(buf, ns, win, content, close_handle, opts)
  opts = opts or {}
  local close_line_idx = opts.close_line_idx
  local on_fold_toggle = opts.on_fold_toggle
  local on_expand_toggle = opts.on_expand_toggle
  local get_content = opts.get_content or function()
    return content
  end

  local close_keys = opts.close_keys or { "q", "<Esc>", "<C-c>" }
  local cr_is_close = vim.tbl_contains(close_keys, "<CR>")
  for _, key in ipairs(close_keys) do
    -- <CR> is bound below so it can toggle a block under the cursor first and
    -- fall back to closing only when the cursor is not on a foldable region.
    if key ~= "<CR>" then
      vim.api.nvim_buf_set_keymap(buf, "n", key, ":close<CR>", { noremap = true, silent = true })
    end
  end

  UrlHover.attach(buf, ns, win, function()
    return get_content().image_placements
  end)

  -- Return the foldable callout header at the given 0-indexed rendered line, or nil.
  ---@param line integer
  ---@return MdRender.CalloutFold?
  local function fold_at(line)
    local cur_content = get_content()
    if on_fold_toggle and cur_content.callout_folds then
      for _, fold in ipairs(cur_content.callout_folds) do
        if fold.header_line == line then return fold end
      end
    end
  end

  -- Return the expandable region containing the given 0-indexed rendered line, or nil.
  ---@param line integer
  ---@return MdRender.ExpandableRegion?
  local function region_at(line)
    local cur_content = get_content()
    if on_expand_toggle and cur_content.expandable_regions then
      for _, region in ipairs(cur_content.expandable_regions) do
        if line >= region.start_line and line <= region.end_line then return region end
      end
    end
  end

  -- Toggle the foldable callout or expandable region under the cursor.
  -- Returns true if something was toggled.
  ---@return boolean
  local function toggle_at_cursor()
    local line = vim.api.nvim_win_get_cursor(0)[1] - 1
    local fold = fold_at(line)
    if fold then
      on_fold_toggle(fold.source_line, not fold.collapsed)
      return true
    end
    local region = region_at(line)
    if region then
      on_expand_toggle(region.block_id, not region.expanded)
      return true
    end
    return false
  end

  -- `za` toggles the block under the cursor (no-op when not on one). Overriding
  -- it buffer-locally also suppresses Vim's default "E490: No fold found".
  vim.keymap.set("n", "za", toggle_at_cursor, { buffer = buf, noremap = true, silent = true })

  -- `<CR>` toggles the block under the cursor and is otherwise a no-op: it is
  -- not a close key by default (closing on Enter is unintuitive — use q / <Esc>
  -- / <C-c>). It still falls back to closing when a caller opts <CR> into
  -- close_keys explicitly (cr_is_close).
  vim.keymap.set("n", "<CR>", function()
    if M.zoom_image_at_cursor(get_content().image_placements) then return end
    if toggle_at_cursor() then return end
    if cr_is_close then vim.cmd.close() end
  end, { buffer = buf, noremap = true, silent = true })

  vim.keymap.set("n", "<LeftRelease>", function()
    local mouse = vim.fn.getmousepos()
    if mouse.winid == win then
      if close_line_idx and close_handle and mouse.line == close_line_idx + 1 then
        close_handle:close_if_valid()
        return
      end

      local cur_content = get_content()
      local click_line = mouse.line - 1 -- 0-indexed
      local click_col = mouse.column - 1

      -- Helper: check if click is on an internal anchor or URL extmark
      local function try_open_url()
        local extmarks = vim.api.nvim_buf_get_extmarks(
          buf,
          ns,
          { click_line, 0 },
          { click_line + 1, 0 },
          { details = true }
        )
        for _, mark in ipairs(extmarks) do
          local _, _, start_col, details = unpack(mark)
          if details.url then
            local end_col = details.end_col or (start_col + 1)
            if click_col >= start_col and click_col < end_col then
              -- Handle internal anchor links by scrolling
              local anchor = details.url:match "^#(.+)$"
              if anchor then
                -- Footnote anchors
                if cur_content.footnote_anchors then
                  local target_line = cur_content.footnote_anchors[anchor]
                  if target_line then
                    vim.api.nvim_win_set_cursor(win, { target_line + 1, 0 })
                    return true
                  end
                end
                -- Heading anchors
                if cur_content.heading_anchors then
                  local target_line = cur_content.heading_anchors[anchor]
                  if target_line then
                    vim.api.nvim_win_set_cursor(win, { target_line + 1, 0 })
                    return true
                  end
                end
                return true
              end
              -- Obsidian links: always open via system handler
              if details.url:match "^obsidian://" then
                vim.notify("Opening: " .. details.url, vim.log.levels.INFO)
                vim.ui.open(details.url)
                return true
              end
              -- External URLs: skip if OSC8 terminal handles them natively
              if M.supports_osc8() then return false end
              vim.notify("Opening: " .. details.url, vim.log.levels.INFO)
              vim.ui.open(details.url)
              return true
            end
          end
        end
        return false
      end

      -- Check for foldable callout header click
      local fold = fold_at(click_line)
      if fold then
        on_fold_toggle(fold.source_line, not fold.collapsed)
        return
      end

      -- An image clicked on opens enlarged, even inside a table that expands
      if M.zoom_image_at_mouse(cur_content.image_placements, mouse) then return end

      -- Check for expandable region click (code blocks / tables)
      local region = region_at(click_line)
      if region then
        -- If click is on a URL, open it instead of toggling expansion
        if try_open_url() then return end
        on_expand_toggle(region.block_id, not region.expanded)
        return
      end

      -- In OSC 8 terminals, the terminal handles link clicks natively.
      try_open_url()
    end
  end, { buffer = buf, noremap = true, silent = true })
end

---@class MdRender.AnimState
---@field frame_ids integer[]  Kitty image IDs for each frame
---@field current integer  current frame index (1-based)
---@field timer any  uv timer for frame cycling
---@field tmp_dir string  temp directory to clean up

---@class MdRender.ImageState
---@field placements MdRender.ImagePlacement[]
---@field image_ids table<string, integer>  path -> Kitty image ID (transmitted)
---@field anims table<string, MdRender.AnimState>  path -> animation state
---@field tasks table<MdRender.ImagePlacement, vim.async.Task>  work started per placement
---@field win integer
---@field redraw_timer any?
---@field autocmd_ids integer[]
---@field cover_key? string  floats over the window when the images were last placed
---@field replace_images fun()  place the images again, without a full repaint

--- Transmit all images and display them. Returns state for re-display and cleanup.
--- `User` event fired after a full-screen repaint, so that everything else
--- drawing straight to the terminal can put itself back.
---
--- Kitty graphics placements and the OSC 66 runs |md-render-text-size| paints
--- both live outside Neovim's grid, and both are destroyed by a full repaint —
--- `redraw!` here, `:mode` there. Whichever module repaints last used to erase
--- the other's work and leave it erased, because neither can observe a repaint
--- it did not perform. Announcing it turns that into a hand-off.
M.REPAINT_EVENT = "MdRenderRepaint"

--- Tell the other terminal-drawing modules that the screen was just repainted.
---@param source string who repainted, so the sender can ignore its own event
function M.announce_repaint(source)
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = M.REPAINT_EVENT,
    modeline = false,
    data = { source = source },
  })
end

--- Every image state whose window is still open. The zoom float covers the
--- other windows, but the terminal draws their images on top of it anyway, so
--- it has to be able to take them down and put them back.
---@type table<MdRender.ImageState, true>
local live_states = {}

--- Take down the images of every window, and keep them down until
--- `resume_images`. Work under way still finishes; it just is not drawn.
function M.suspend_images()
  local image = require "md-render.image"
  for state in pairs(live_states) do
    if not state.suspended then
      state.suspended = true
      if state.anim_timer then state.anim_timer:stop() end
      for _, id in pairs(state.image_ids) do
        image.clear_placements(id)
      end
      for _, anim in pairs(state.anims) do
        local id = anim.frame_ids[anim.current]
        if id then image.clear_placements(id) end
      end
    end
  end
end

--- Put back the images `suspend_images` took down.
function M.resume_images()
  for state in pairs(live_states) do
    if state.suspended then
      state.suspended = nil
      state.start_anim_timer()
      state.schedule_redraw()
    end
  end
end

--- The image under a position in a rendered buffer.
---
--- `col` is a display column. When it is given the image has to span it;
--- `loose` relaxes that to "the first image on the line" for the cursor, which
--- sits in column 0 of the blank rows an image is drawn over.
---@param placements MdRender.ImagePlacement[]?
---@param line integer 0-indexed rendered line
---@param col integer? 0-indexed display column
---@param loose boolean?
---@return MdRender.ImagePlacement?
function M.image_at(placements, line, col, loose)
  local first
  for _, p in ipairs(placements or {}) do
    if line >= p.line and line < p.line + (p.rows or 1) then
      if col == nil or (col >= p.col and col < p.col + (p.cols or 1)) then return p end
      first = first or p
    end
  end
  if loose then return first end
  return nil
end

--- Open the image under the cursor enlarged, if there is one.
---@param placements MdRender.ImagePlacement[]?
---@return boolean opened
function M.zoom_image_at_cursor(placements)
  local line = vim.api.nvim_win_get_cursor(0)[1] - 1
  local p = M.image_at(placements, line, vim.fn.virtcol "." - 1, true)
  return p ~= nil and require("md-render.image_zoom").open(p)
end

--- The display column a mouse position points at in its window's text.
---
--- Worked out from the screen column, since the rows an image is drawn over
--- can be empty, and `column` stops at the end of the line.
---@param mouse { winid: integer, screencol: integer }
---@return integer 0-indexed
function M.mouse_display_col(mouse)
  local win = mouse.winid
  local info = vim.fn.getwininfo(win)[1] or {}
  local left_border = 0
  local cfg = vim.api.nvim_win_get_config(win)
  local border = cfg.relative ~= "" and cfg.border or nil
  if type(border) == "table" then
    local left = border[8]
    if type(left) == "table" then left = left[1] end
    if left and left ~= "" then left_border = vim.api.nvim_strwidth(left) end
  elseif border and border ~= "none" and border ~= "" then
    left_border = 1
  end
  local text_start = vim.api.nvim_win_get_position(win)[2] + left_border + (info.textoff or 0)
  return mouse.screencol - 1 - text_start + (info.leftcol or 0)
end

--- Open the image under the mouse enlarged, if there is one.
---@param placements MdRender.ImagePlacement[]?
---@param mouse { winid: integer, line: integer, screencol: integer }
---@return boolean opened
function M.zoom_image_at_mouse(placements, mouse)
  if mouse.line < 1 then return false end
  local p = M.image_at(placements, mouse.line - 1, M.mouse_display_col(mouse))
  return p ~= nil and require("md-render.image_zoom").open(p)
end

--- Whether a placement's image still has to be produced — rendered from its
--- source or downloaded — before there is a file to transmit.
---
--- These are the placements that reach `process_placement` without a `path`,
--- and the reason the retry in `place_images` cannot be keyed on `path` alone.
--- A remote image whose last download failed is left out. Its placeholder
--- already says why, and asking again on every rebuild would loop: the failure
--- rebuilds the content to show the reason, and the rebuild would ask again.
--- Opening the view afresh is what tries it again (`setup_images` asks for
--- every placement near the viewport without consulting this).
---@param placement MdRender.ImagePlacement
---@return boolean
local function has_async_source(placement)
  if placement.mermaid_source ~= nil or placement.plantuml_source ~= nil then return true end
  return placement.src_url ~= nil and not require("md-render.image").get_download_error(placement.src_url)
end

--- Identify the floats over a window, so that two moments can be compared.
---@param win integer
---@return string
local function cover_key(win)
  local info = vim.fn.getwininfo(win)[1]
  if not info then return "" end
  local parts = {}
  for _, r in ipairs(require("md-render.cover").rects(win)) do
    -- One beside the window hides nothing.
    if
      r.top < info.winrow + info.height + 2
      and r.bottom >= info.winrow
      and r.left < info.wincol + info.width + 2
      and r.right >= info.wincol
    then
      table.insert(parts, ("%d:%d:%d:%d"):format(r.top, r.left, r.bottom, r.right))
    end
  end
  table.sort(parts)
  return table.concat(parts, ";")
end

local float_watch_ns = nil
local float_watch_pending = false

--- Put the images back whenever a float over them opens, moves or closes.
---
--- A decoration provider rather than `WinNew` / `WinClosed`: those stay silent
--- under 'eventignore' and when a float only moves, and the command line and
--- the popup menu of a plugin come and go without `SafeState`.
local function watch_floats()
  if float_watch_ns then return end
  float_watch_ns = vim.api.nvim_create_namespace "md_render_image_floats"
  vim.api.nvim_set_decoration_provider(float_watch_ns, {
    on_end = function()
      if float_watch_pending or not next(live_states) then return end
      float_watch_pending = true
      -- After Neovim has sent what it has just drawn.
      vim.schedule(function()
        float_watch_pending = false
        for state in pairs(live_states) do
          if
            not state.suspended
            and vim.api.nvim_win_is_valid(state.win)
            and state.cover_key
            and cover_key(state.win) ~= state.cover_key
          then
            state.replace_images()
          end
        end
      end)
    end,
  })
end

---@param win integer
---@param content MdRender.Content
---@param ns integer?
---@param opts? { buf?: integer, build_content?: fun(): MdRender.Content, on_content_applied?: fun(content: MdRender.Content) }
---@return MdRender.ImageState?
function M.setup_images(win, content, ns, opts)
  if not content.image_placements or #content.image_placements == 0 then return nil end

  local image = require "md-render.image"
  if not image.supports_kitty() then return nil end

  -- Clear all stale images from terminal on first use per Neovim session.
  -- Previous sessions may have left image data in terminal memory (IDs persist
  -- across Neovim restarts but cleanup commands may not have been processed).
  image.clear_all()

  ---@type MdRender.ImageState
  local state = {
    placements = content.image_placements,
    image_ids = {},
    anims = {},
    tx_dims = {}, -- path → {w, h}: actual transmitted image dimensions
    win = win,
    redraw_timer = nil,
    autocmd_ids = {},
  }
  live_states[state] = true
  watch_floats()

  -- When opts.buf and opts.build_content are provided, automatically rebuild
  -- content after URL image downloads so that layout reflects actual image
  -- dimensions. Debounced to avoid cascading rebuilds.
  local on_download
  if opts and opts.buf and opts.build_content then
    on_download = function()
      if state._rebuild_timer then state._rebuild_timer:stop() end
      state._rebuild_timer = vim.defer_fn(function()
        state._rebuild_timer = nil
        if not vim.api.nvim_win_is_valid(win) then return end
        local buf = opts.buf
        if not vim.api.nvim_buf_is_valid(buf) then return end
        local new_content = opts.build_content()
        local was_modifiable = vim.bo[buf].modifiable
        vim.bo[buf].modifiable = true
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        M.apply_content_to_buffer(buf, ns, new_content)
        vim.bo[buf].modifiable = was_modifiable
        M.update_images(state, win, new_content)
        -- A download changes how many rows an image occupies, so every line
        -- below it moves. Anything else anchored to rendered line numbers has
        -- to be told, or it keeps pointing at the pre-rebuild layout.
        if opts.on_content_applied then opts.on_content_applied(new_content) end
      end, 150)
    end
  end

  -- Forward declarations (these are defined after redraw_images but referenced
  -- from the retry logic inside it)
  local process_placement
  local in_flight

  --- Work started for a placement, so a scroll does not start it a second time
  --- and tearing the window down can stop it.
  ---
  --- Entries are kept after the task finishes: that a placement was *ever*
  --- asked for is what stops `place_images` from re-running a download that
  --- failed on every subsequent scroll. Weak keys, because a rebuild replaces
  --- every placement object and the old ones should not be held here.
  ---@type table<MdRender.ImagePlacement, vim.async.Task>
  local tasks = setmetatable({}, { __mode = "k" })
  state.tasks = tasks

  -- Redraw all images (called after redraw! to re-place all at once)
  local MAX_RETRIES = 3
  -- Placements whose buffer rows fall within ±LAZY_PADDING rows of the
  -- visible viewport are eagerly transmitted. Off-screen placements are
  -- skipped until the user scrolls them into view, which avoids flooding the
  -- terminal (WezTerm/Kitty) with PNG decode work for files that contain
  -- many images of which only a few are actually visible at once.
  local LAZY_PADDING = 10

  local function placement_near_viewport(placement)
    if not vim.api.nvim_win_is_valid(state.win) then return false end
    local wininfo = vim.fn.getwininfo(state.win)[1]
    if not wininfo then return false end
    local topline = wininfo.topline - 1
    local win_height = wininfo.height -- excludes winbar; matches put_image()
    local p_start = placement.line or 0
    local p_end = p_start + (placement.rows or 1) - 1
    return p_end >= topline - LAZY_PADDING and p_start < topline + win_height + LAZY_PADDING
  end

  local function place_images()
    if not vim.api.nvim_win_is_valid(state.win) then return end
    if state.suspended then return end

    -- Retry transmit for images that have a path but no ID (up to MAX_RETRIES).
    -- Skip placements whose conversion is already in flight to avoid spawning
    -- duplicate sips/ffmpeg processes when the user scrolls during conversion.
    -- Also skip placements far from the viewport: they will retry naturally
    -- when WinScrolled brings them within range, and skipping them here
    -- prevents bulk transmission of off-screen images.
    for _, placement in ipairs(state.placements) do
      if
        placement.path
        and not state.image_ids[placement.path]
        and not state.anims[placement.path]
        and not in_flight(placement)
        and (not placement._retries or placement._retries < MAX_RETRIES)
        and placement_near_viewport(placement)
      then
        placement._retries = (placement._retries or 0) + 1
        process_placement(placement)
      elseif has_async_source(placement) and not tasks[placement] and placement_near_viewport(placement) then
        -- A diagram or a remote image that was off-screen when the
        -- window opened has no `path` yet, so the branch above can never pick
        -- it up and it would sit on its placeholder forever. Scrolling it into
        -- view is what asks for it — the same laziness static images get,
        -- rather than rendering and downloading everything up front.
        process_placement(placement)
      end
    end

    -- Batch all image placement commands into a single term_write to
    -- avoid per-image TTY open/close overhead and ensure atomicity.
    state.cover_key = cover_key(state.win)
    image.begin_batch()
    local ok, err = pcall(function()
      -- Clear existing placements before re-placing.
      for _, id in pairs(state.image_ids) do
        image.clear_placements(id)
      end
      -- Clear only the currently displayed animation frame (not all frames).
      -- Previous frames have no active placement, so clearing them is unnecessary.
      for _, anim in pairs(state.anims) do
        local current_id = anim.frame_ids[anim.current]
        if current_id then image.clear_placements(current_id) end
      end
      for _, placement in ipairs(state.placements) do
        local anim = state.anims[placement.path]
        if anim then
          local id = anim.frame_ids[anim.current]
          if id then
            image.put_image(
              id,
              state.win,
              placement.line,
              placement.col,
              placement.cols,
              placement.rows,
              nil,
              placement.img_w,
              placement.img_h
            )
          end
        else
          local id = state.image_ids[placement.path]
          if id then
            image.put_image(
              id,
              state.win,
              placement.line,
              placement.col,
              placement.cols,
              placement.rows,
              nil,
              placement.img_w,
              placement.img_h
            )
          end
        end
      end
    end)
    image.flush_batch()
    if not ok then vim.notify("md-render: image redraw error: " .. tostring(err), vim.log.levels.WARN) end
  end

  -- Single shared animation timer for all animated images.
  -- Having one timer (instead of per-animation timers) avoids redundant
  -- place_images() calls that cause flickering when multiple animations
  -- are visible at the same time.
  local anim_timer = (vim.uv or vim.loop).new_timer()
  state.anim_timer = anim_timer

  local function start_anim_timer()
    -- Check if any animation has multiple frames
    local has_multi = false
    for _, anim in pairs(state.anims) do
      if #anim.frame_ids > 1 then
        has_multi = true
        break
      end
    end
    if not has_multi then
      anim_timer:stop()
      return
    end
    if anim_timer:is_active() or state.suspended then return end
    anim_timer:start(
      200,
      200,
      vim.schedule_wrap(function()
        if not vim.api.nvim_win_is_valid(state.win) or state.suspended then
          anim_timer:stop()
          return
        end
        -- Clear only animation previous frames, then re-place ALL images.
        -- - Animation frames must be cleared for the new frame to show
        --   (WezTerm doesn't visually replace overlapping placements).
        -- - Static images are NOT cleared but still re-placed every tick
        --   because WezTerm removes placements when TUI rewrites cells.
        -- - Clearing must happen BEFORE placing (clear after put causes
        --   WezTerm to remove the just-placed images too).
        for _, anim in pairs(state.anims) do
          if #anim.frame_ids > 1 then
            local prev_id = anim.frame_ids[anim.current]
            anim.current = anim.current % #anim.frame_ids + 1
            if prev_id then image.clear_placements(prev_id) end
          end
        end
        image.begin_batch()
        local ok, err = pcall(function()
          for _, placement in ipairs(state.placements) do
            local anim = state.anims[placement.path]
            if anim then
              local id = anim.frame_ids[anim.current]
              if id then
                image.put_image(
                  id,
                  state.win,
                  placement.line,
                  placement.col,
                  placement.cols,
                  placement.rows,
                  nil,
                  placement.img_w,
                  placement.img_h
                )
              end
            else
              local id = state.image_ids[placement.path]
              if id then
                image.put_image(
                  id,
                  state.win,
                  placement.line,
                  placement.col,
                  placement.cols,
                  placement.rows,
                  nil,
                  placement.img_w,
                  placement.img_h
                )
              end
            end
          end
        end)
        image.flush_batch()
        if not ok then vim.notify("md-render: animation error: " .. tostring(err), vim.log.levels.WARN) end
      end)
    )
  end

  -- Pause all animation timers (during scroll/redraw to avoid racing with redraw!)
  local function pause_anim_timers()
    anim_timer:stop()
  end

  -- Resume all animation timers
  local function resume_anim_timers()
    start_anim_timer()
  end

  local function redraw_images()
    state.redraw_timer = nil
    if not vim.api.nvim_win_is_valid(state.win) then return end
    -- A full repaint would also wipe the zoom float's image.
    if state.suspended then return end
    -- Pause animation during redraw! to prevent concurrent placement writes
    pause_anim_timers()
    if is_wezterm() then
      -- WezTerm clears all Kitty Graphics placements on redraw!.
      -- Skip redraw! (screen is already up-to-date after WinScrolled)
      -- and wrap clear+place in a synchronized update (DEC mode 2026)
      -- so the terminal renders the transition atomically — no flash.
      -- Note: we cannot wrap redraw! itself because Neovim's TUI uses
      -- its own ?2026 sequences that would end our sync block prematurely.
      image.begin_sync_update()
      place_images()
      image.end_sync_update()
      resume_anim_timers()
    else
      vim.cmd "redraw!"
      vim.schedule(function()
        place_images()
        resume_anim_timers()
        M.announce_repaint "image"
      end)
    end
  end

  local function schedule_redraw()
    if state.redraw_timer then state.redraw_timer:stop() end
    -- Pause animations immediately on scroll to stop terminal writes
    pause_anim_timers()
    state.redraw_timer = vim.defer_fn(function()
      redraw_images()
    end, 50)
  end

  --- Clear placeholder text from buffer lines for a given placement.
  --- Replaces the image area lines with spaces so the text doesn't show through
  --- the Kitty graphics overlay.
  ---@param placement MdRender.ImagePlacement
  local function clear_placeholder_text(placement, num_rows)
    if not ns then return end
    if not vim.api.nvim_win_is_valid(state.win) then return end
    local buf = vim.api.nvim_win_get_buf(state.win)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local line_count = vim.api.nvim_buf_line_count(buf)
    local start_line = placement.line
    local end_line = math.min(placement.line + num_rows - 1, line_count - 1)
    -- Find lines that have MdRenderImagePlaceholder extmarks
    local placeholder_lines = {}
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns, { start_line, 0 }, { end_line, -1 }, { details = true })
    for _, mark in ipairs(marks) do
      if mark[4] and mark[4].hl_group == "MdRenderImagePlaceholder" then
        placeholder_lines[mark[2]] = true -- mark[2] is the line number
        vim.api.nvim_buf_del_extmark(buf, ns, mark[1])
      end
    end
    -- Only replace text on lines that had placeholder extmarks
    if next(placeholder_lines) then
      local was_modifiable = vim.bo[buf].modifiable
      vim.bo[buf].modifiable = true
      for line_idx in pairs(placeholder_lines) do
        if line_idx < line_count then
          local old_line = vim.api.nvim_buf_get_lines(buf, line_idx, line_idx + 1, false)[1]
          if old_line then
            local replacement = string.rep(" ", #old_line)
            vim.api.nvim_buf_set_lines(buf, line_idx, line_idx + 1, false, { replacement })
          end
        end
      end
      vim.bo[buf].modifiable = was_modifiable
      -- Clear 'modified' synchronously: with buftype=acwrite (toggle/split
      -- render bufs), an async image-placement write here would otherwise
      -- leave the buffer marked dirty until the TextChanged-based reset
      -- catches up, which races with :qa.
      vim.bo[buf].modified = false
    end
  end

  --- Transmit animated frames and set up animation timer.
  --- Shared by both animated GIF and video processing paths.
  --- If the same path was already transmitted, reuses frame IDs and
  --- animation state (avoids duplicate frame transmission).
  --- Show `placement` as an animation, extracting and transmitting the frames
  --- if this is the first placement to ask for them.
  ---
  --- The same file is routinely placed more than once — the same video in the
  --- English and Japanese sections of a README — and `transmit_animated_async`
  --- deduplicates the runs itself, so every placement here can just ask.
  ---@async
  ---@param path string
  ---@param placement MdRender.ImagePlacement
  ---@param placeholder_rows integer
  local function setup_animation(path, placement, placeholder_rows)
    --- Point a placement at frames that exist, and take their real size.
    ---@param frame_w integer?
    ---@param frame_h integer?
    local function adopt(frame_w, frame_h)
      if frame_w and frame_h then
        placement.img_w = frame_w
        placement.img_h = frame_h
      end
      clear_placeholder_text(placement, placeholder_rows)
      schedule_redraw()
    end

    -- Frames for this file are already in the terminal
    local existing = state.anims[path]
    if existing then
      adopt(existing.frame_w, existing.frame_h)
      return
    end

    local frame_ids, tmp_dir, frame_w, frame_h = async.await(2, image.transmit_animated_async, path)
    if not frame_ids or not vim.api.nvim_win_is_valid(state.win) then return end
    state.image_ids[path] = frame_ids[1]
    state.anims[path] = {
      frame_ids = frame_ids,
      current = 1,
      tmp_dir = tmp_dir,
      frame_w = frame_w,
      frame_h = frame_h,
    }
    adopt(frame_w, frame_h)
    -- Only a multi-frame sequence needs the timer; a single frame is a
    -- static image that happens to have arrived this way.
    if #frame_ids > 1 then start_anim_timer() end
  end

  --- Size the placement from the file, then transmit it and clear the
  --- placeholder rows it was standing on.
  ---@async
  ---@param placement MdRender.ImagePlacement
  ---@param path string
  local function show(placement, path)
    if not vim.api.nvim_win_is_valid(state.win) then return end

    placement.path = path

    -- Save original placeholder row count before recalculation
    local placeholder_rows = placement.rows

    -- Auto-detect video content when not already flagged (e.g. URL without extension)
    if not placement.video and image.is_video_content(path) then placement.video = true end

    --- Take the file's real size, unless the table renderer already computed a
    --- size for us — recalculating would undo its symmetric centering.
    ---@param img_w integer?
    ---@param img_h integer?
    local function size_from(img_w, img_h)
      if not (img_w and img_h) then return end
      if not placement.img_w then
        placement.cols, placement.rows = image.calc_display_size(img_w, img_h, placement.cols, placement.rows)
      end
      placement.img_w = img_w
      placement.img_h = img_h
    end

    if placement.video then
      -- Video: always animated, and only ffprobe knows how big it is
      placement.animated = true
      size_from(async.await(2, image.video_dimensions_async, path))
      if not vim.api.nvim_win_is_valid(state.win) then return end
      setup_animation(path, placement, placeholder_rows)
      return
    end

    placement.animated = image.is_animated_gif(path)
    size_from(image.image_dimensions(path))

    if placement.animated then
      setup_animation(path, placement, placeholder_rows)
      return
    end

    local id, tx_w, tx_h = async.await(2, image.transmit_image_async, path)
    if not id or not vim.api.nvim_win_is_valid(state.win) then return end
    -- Update dimensions to match the actually transmitted image
    -- (conversion may have resized it, e.g. large JPEG → 2000px PNG)
    if tx_w and tx_h then
      placement.img_w = tx_w
      placement.img_h = tx_h
    end
    -- Persist transmitted dimensions so rebuilds can restore them
    -- on fresh placement objects (avoids JPEG→PNG dimension mismatch).
    state.tx_dims[path] = { placement.img_w, placement.img_h }
    -- Clear all placeholder lines (using original count before recalculation)
    clear_placeholder_text(placement, placeholder_rows)
    state.image_ids[path] = id
    -- Use schedule_redraw to re-place ALL images together after redraw!
    schedule_redraw()
  end

  --- Produce the placement's file, if it does not have one yet.
  ---@async
  ---@param placement MdRender.ImagePlacement
  ---@return string? path
  local function produce(placement)
    if placement.mermaid_source then
      local path = async.await(2, image.render_mermaid_async, placement.mermaid_source)
      if path then placement.mermaid_source = nil end
      return path
    elseif placement.plantuml_source then
      local path = async.await(2, image.render_plantuml_async, placement.plantuml_source)
      if path then placement.plantuml_source = nil end
      return path
    elseif placement.src_url then
      local download = placement.video and image.download_video_async or image.download_async
      return async.await(2, download, placement.src_url)
    end
    return nil
  end

  --- Download or render the placement's image if needed, then display it.
  ---@async
  ---@param placement MdRender.ImagePlacement
  local function process_placement_async(placement)
    if placement.path then
      show(placement, placement.path)
      return
    end

    local path = produce(placement)
    if not path then
      -- A failed download rebuilds too, so the placeholder can say why in
      -- place of "Loading image...".
      if on_download and placement.src_url and image.get_download_error(placement.src_url) then on_download() end
      return
    end
    -- A file that did not exist when the content was built changes how many
    -- rows it needs, so everything below it moves. Rebuilding is what puts it
    -- in the right place; the rebuild comes back around through
    -- `update_images` with a placement sized for the real image.
    if on_download then
      on_download()
    else
      show(placement, path)
    end
  end

  -- The initial paint asks for every placement near the viewport at once, and
  -- sending a screenful of large PNGs in one burst makes the terminal
  -- (WezTerm/Kitty) block its UI thread while it reads and decodes them all —
  -- a multi-second freeze of the whole terminal. Bound how many placements are
  -- in flight instead of how fast they are started, so the pacing survives
  -- scrolling, rebuilds, and retries rather than applying only to the first
  -- pass. Downloads are the other side of the trade: too low a limit and a page
  -- of remote images fetches them almost one at a time.
  local MAX_IN_FLIGHT = 4
  local permits = async.semaphore(MAX_IN_FLIGHT)

  --- Whether a placement's work is still running.
  ---@param placement MdRender.ImagePlacement
  ---@return boolean
  in_flight = function(placement)
    local task = tasks[placement]
    return task ~= nil and task:status() ~= "completed"
  end

  ---@param placement MdRender.ImagePlacement
  process_placement = function(placement)
    if in_flight(placement) then return end
    tasks[placement] = async.run(function()
      permits:with(function()
        -- The window can go, and the placement can scroll away, while this is
        -- queued behind a permit.
        if not vim.api.nvim_win_is_valid(state.win) then return end
        process_placement_async(placement)
      end)
    end)
  end

  -- Expose internal functions so update_images can reuse transmitted data
  -- instead of tearing down and re-transmitting everything.
  state.schedule_redraw = schedule_redraw
  state.replace_images = function()
    image.begin_sync_update()
    place_images()
    image.end_sync_update()
  end
  state.process_placement = process_placement
  state.clear_placeholder_text = clear_placeholder_text
  state.start_anim_timer = start_anim_timer

  -- Ask for everything near the viewport; the semaphore decides how much of it
  -- happens at once. Off-screen placements are skipped entirely on this pass
  -- and only transmitted later via the WinScrolled-driven retry in
  -- place_images, so the user's first paint costs what is actually visible
  -- (typically 1-2 images) rather than the file's total image count.
  for _, placement in ipairs(state.placements) do
    if placement_near_viewport(placement) then process_placement(placement) end
  end
  schedule_redraw()

  -- Re-display on scroll and cursor movement; clean up on window close
  local augroup = vim.api.nvim_create_augroup("md_render_images_" .. win, { clear = true })
  for _, event in ipairs { "WinScrolled", "CursorMoved", "CursorMovedI" } do
    local id = vim.api.nvim_create_autocmd(event, {
      group = augroup,
      callback = function(ev)
        -- WinScrolled: check if it's our window
        if event == "WinScrolled" then
          if tostring(ev.match) ~= tostring(state.win) then return end
        else
          -- CursorMoved: check if cursor is in our window
          if vim.api.nvim_get_current_win() ~= state.win then return end
        end
        schedule_redraw()
      end,
    })
    table.insert(state.autocmd_ids, id)
  end

  -- Somebody else repainted the screen, which dropped our placements with it.
  -- Not filtered by window: a full repaint clears the whole screen, so every
  -- image state has to put itself back, not just the one that was scrolled.
  table.insert(
    state.autocmd_ids,
    vim.api.nvim_create_autocmd("User", {
      group = augroup,
      pattern = M.REPAINT_EVENT,
      callback = function(ev)
        if type(ev.data) == "table" and ev.data.source == "image" then return end
        place_images()
      end,
    })
  )

  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    pattern = tostring(win),
    once = true,
    callback = function()
      M.cleanup_images(state)
    end,
  })

  return state
end

--- Update image state with new content (after fold/expand toggle).
--- Preserves already-transmitted images to avoid flickering; only updates
--- placement positions and transmits genuinely new images.
---@param state MdRender.ImageState?
---@param win integer
---@param content MdRender.Content
---@return MdRender.ImageState?
function M.update_images(state, win, content)
  -- No previous state: full setup from scratch
  if not state then return M.setup_images(win, content, nil) end

  -- No images in new content: full cleanup
  if not content.image_placements or #content.image_placements == 0 then
    M.cleanup_images(state)
    return nil
  end

  local image = require "md-render.image"

  -- Build set of paths present in new placements
  local new_paths = {}
  for _, p in ipairs(content.image_placements) do
    if p.path then new_paths[p.path] = true end
  end

  -- Remove images no longer in placements
  for path, id in pairs(state.image_ids) do
    if not new_paths[path] then
      image.delete_image(id)
      state.image_ids[path] = nil
    end
  end
  for path, anim in pairs(state.anims) do
    if not new_paths[path] then
      for _, fid in ipairs(anim.frame_ids) do
        image.delete_image(fid)
      end
      if anim.tmp_dir then vim.fn.delete(anim.tmp_dir, "rf") end
      state.anims[path] = nil
    end
  end
  -- Restart or stop shared timer based on remaining animations
  state.start_anim_timer()

  -- Update placements to new positions
  state.placements = content.image_placements

  -- For each placement: clear placeholder text for already-transmitted images,
  -- transmit genuinely new images via the original process_placement closure.
  -- Nothing here writes to the terminal — `clear_placeholder_text` is buffer
  -- work and `process_placement` only starts a task — so there is nothing to
  -- batch; the writes are grouped where they happen, in `place_images` and in
  -- the frame transmit.
  for _, placement in ipairs(state.placements) do
    if placement.path then
      if state.image_ids[placement.path] or state.anims[placement.path] then
        -- Restore transmitted dimensions on fresh placement objects so that
        -- cropping calculations in put_image use the actual image size (JPEG→PNG
        -- conversion may have changed dimensions, e.g. EXIF rotation applied).
        local dims = state.tx_dims[placement.path]
        if dims then
          placement.img_w = dims[1]
          placement.img_h = dims[2]
        end
        local anim = state.anims[placement.path]
        if anim then
          if anim.frame_w then placement.img_w = anim.frame_w end
          if anim.frame_h then placement.img_h = anim.frame_h end
        end
        -- Already transmitted — just clear placeholder text so it doesn't
        -- show through the graphics overlay.
        state.clear_placeholder_text(placement, placement.rows)
      else
        -- New image: transmit, clear placeholder, and register in state
        state.process_placement(placement)
      end
    elseif has_async_source(placement) then
      state.process_placement(placement)
    end
  end

  -- Re-place all images at their updated positions
  state.schedule_redraw()

  return state
end

--- Clean up all images and autocmds
---@param state MdRender.ImageState?
function M.cleanup_images(state)
  if not state then return end
  local image = require "md-render.image"
  live_states[state] = nil

  -- Stop work still under way rather than letting it run to completion against
  -- a window that is going away. Closing a task wakes it where it is waiting,
  -- so the ffmpeg behind a video the user just closed does not keep going and
  -- then transmit its frames into nothing.
  for _, task in pairs(state.tasks or {}) do
    task:close()
  end

  -- Stop download-rebuild timer
  if state._rebuild_timer then state._rebuild_timer:stop() end

  -- Delete static images from terminal
  local ids = {}
  for _, id in pairs(state.image_ids) do
    table.insert(ids, id)
  end

  -- Stop shared animation timer, delete frame images, clean up temp dirs
  if state.anim_timer then
    state.anim_timer:stop()
    if not state.anim_timer:is_closing() then state.anim_timer:close() end
  end
  for _, anim in pairs(state.anims or {}) do
    for _, fid in ipairs(anim.frame_ids) do
      table.insert(ids, fid)
    end
    if anim.tmp_dir then vim.fn.delete(anim.tmp_dir, "rf") end
  end

  image.delete_images(ids)
  -- Robust fallback: some terminals (Ghostty) may not support per-ID deletion.
  -- Only when nothing else is showing images: deleting everything would take
  -- the document's images with it when the zoom float over it closes.
  if next(live_states) == nil then image.delete_all() end

  -- Stop redraw timer
  if state.redraw_timer then state.redraw_timer:stop() end

  -- Remove autocmds
  pcall(vim.api.nvim_del_augroup_by_name, "md_render_images_" .. state.win)
end

return M
