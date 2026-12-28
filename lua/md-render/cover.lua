--- What is drawn on top of a window. Scaled text and images are painted by the
--- terminal, over anything Neovim draws, so both have to keep clear of it.
local M = {}

--- A screen rectangle, 1-indexed and inclusive.
---@class MdRender.Rect
---@field top integer
---@field left integer
---@field bottom integer
---@field right integer

--- The screen rectangle a float covers, border and winbar included.
---@param win integer
---@return MdRender.Rect?
local function frame_rect(win)
  local info = vim.fn.getwininfo(win)[1]
  if not info then return nil end
  local border = vim.api.nvim_win_get_config(win).border
  local t, r, b, l = 0, 0, 0, 0
  if type(border) == "table" and #border > 0 then
    -- Clockwise from the top-left corner; a shorter list repeats.
    local function present(i)
      local c = border[(i - 1) % #border + 1]
      if type(c) == "table" then c = c[1] end
      return c ~= nil and c ~= ""
    end
    t, r, b, l = present(2) and 1 or 0, present(4) and 1 or 0, present(6) and 1 or 0, present(8) and 1 or 0
  elseif type(border) == "string" and border ~= "none" and border ~= "" then
    t, r, b, l = 1, 1, 1, 1
  end
  -- `winrow` / `wincol` are the frame, so they already point at the border.
  return {
    top = info.winrow,
    left = info.wincol,
    bottom = info.winrow + t + (info.winbar or 0) + info.height + b - 1,
    right = info.wincol + l + info.width + r - 1,
  }
end

--- Floats drawn above `win`: anything floating over a split, and floats at
--- least as high as `win` when it is itself a float. An equal `zindex` counts,
--- as the float opened later goes on top; counting one that is underneath
--- only costs a heading its scale, or an image the part behind it. The built-in
--- popup menu is no window, so it is added on its own.
---@param win integer
---@return MdRender.Rect[]
function M.rects(win)
  local own = vim.api.nvim_win_get_config(win)
  local own_z = own.relative ~= "" and (own.zindex or 50) or nil
  local rects = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(win))) do
    if w ~= win then
      local cfg = vim.api.nvim_win_get_config(w)
      if cfg.relative ~= "" and not cfg.hide and (own_z == nil or (cfg.zindex or 50) >= own_z) then
        table.insert(rects, frame_rect(w))
      end
    end
  end
  local pum = vim.fn.pum_getpos()
  if pum.row then
    table.insert(rects, {
      top = pum.row + 1,
      left = pum.col + 1,
      bottom = pum.row + pum.height,
      right = pum.col + pum.width + (pum.scrollbar and 1 or 0),
    })
  end
  return rects
end

--- What is left of `rect` once every one of `covers` is cut out of it, as
--- rectangles that do not overlap.
---@param rect MdRender.Rect
---@param covers MdRender.Rect[]
---@return MdRender.Rect[]
function M.subtract(rect, covers)
  local pieces = { rect }
  for _, c in ipairs(covers) do
    local rest = {}
    for _, p in ipairs(pieces) do
      local top, bottom = math.max(p.top, c.top), math.min(p.bottom, c.bottom)
      local left, right = math.max(p.left, c.left), math.min(p.right, c.right)
      if top > bottom or left > right then
        table.insert(rest, p)
      else
        local function add(t, l, b, r)
          if t <= b and l <= r then table.insert(rest, { top = t, left = l, bottom = b, right = r }) end
        end
        add(p.top, p.left, top - 1, p.right)
        add(top, p.left, bottom, left - 1)
        add(top, right + 1, bottom, p.right)
        add(bottom + 1, p.left, p.bottom, p.right)
      end
    end
    pieces = rest
  end
  return pieces
end

return M
