--- Image display support for md-render.nvim
--- Uses Kitty Graphics Protocol to display images in terminal.
--- Supports PNG, JPEG, and WebP formats.
---
--- Two-phase approach:
---   1. transmit_image(): send image data to terminal with a=t (store, no display)
---   2. put_image(): display stored image at cursor with a=p (lightweight, repeatable)
--- This allows re-displaying images after redraws without retransmitting data.
---
--- Terminal output goes through `vim.api.nvim_ui_send` (Neovim >= 0.12), which
--- emits a "ui_send" event to the attached TUI. This avoids the /dev/tty open
--- dance and survives `:restart`.

local M = {}

local uv = vim.uv or vim.loop
local ffi = require "ffi"
local async = require "md-render.async"
local cover = require "md-render.cover"
local tty_mod = require "md-render.tty"

local IS_WINDOWS = ffi.os == "Windows"

-- ============================================================================
-- Configuration
-- ============================================================================

---@class MdRender.Image.Config
---@field plantuml_server string? base URL of a PlantUML server, e.g. `"https://www.plantuml.com/plantuml"`

---@type MdRender.Image.Config
local config = {
  -- Unset on purpose. A PlantUML fence is rendered by a local `plantuml` or
  -- `java -jar $PLANTUML_JAR` if there is one; naming a server here is what
  -- allows the source of a diagram to leave the machine, and nothing else
  -- turns that on.
  plantuml_server = nil,
}

--- Configure image rendering.
---@param opts? MdRender.Image.Config
function M.setup(opts)
  opts = opts or {}
  if opts.plantuml_server ~= nil then
    config.plantuml_server = opts.plantuml_server ~= "" and opts.plantuml_server or nil
  end
end

---@return MdRender.Image.Config
function M.config()
  return config
end

-- ============================================================================
-- Batched terminal writes
-- ============================================================================

local _batch_buffer = nil
local _batch_stack = nil

---@param data string
local function term_write(data)
  if data == "" then return end
  if _batch_buffer then
    table.insert(_batch_buffer, data)
    return
  end
  vim.api.nvim_ui_send(data)
end

--- Push a mouse pointer shape onto the terminal's stack (OSC 22, as kitty
--- defines it). `pop_pointer_shape` restores whatever was there before, so
--- nothing has to remember it. A terminal that does not know the sequence
--- ignores it.
---@param name string a CSS cursor name, e.g. "pointer"
function M.push_pointer_shape(name)
  if type(vim.api.nvim_ui_send) ~= "function" then return end
  vim.api.nvim_ui_send("\x1b]22;>" .. name .. "\x1b\\")
end

--- Pop the shape `push_pointer_shape` pushed.
function M.pop_pointer_shape()
  if type(vim.api.nvim_ui_send) ~= "function" then return end
  vim.api.nvim_ui_send "\x1b]22;<\x1b\\"
end

local function move_cursor(x, y)
  term_write("\x1b[" .. y .. ";" .. x .. "H")
end

--- Start batching terminal writes. Subsequent term_write calls accumulate
--- in memory instead of writing to the terminal immediately.
--- Supports nesting: inner batches append to the parent batch on flush.
function M.begin_batch()
  if _batch_buffer then
    -- Already batching: push current buffer onto stack
    _batch_stack = _batch_stack or {}
    table.insert(_batch_stack, _batch_buffer)
  end
  _batch_buffer = {}
end

--- Flush all accumulated terminal writes as a single write operation.
--- If nested, appends to the parent batch instead of writing to terminal.
function M.flush_batch()
  if not _batch_buffer then return end
  local data = table.concat(_batch_buffer)
  -- Pop parent batch if nested
  if _batch_stack and #_batch_stack > 0 then
    _batch_buffer = table.remove(_batch_stack)
    if data ~= "" then table.insert(_batch_buffer, data) end
  else
    _batch_buffer = nil
    if data ~= "" then term_write(data) end
  end
end

-- ============================================================================
-- Synchronized terminal update (DEC private mode 2026)
-- ============================================================================

--- Begin synchronized update. The terminal buffers all subsequent output
--- and renders it atomically when end_sync_update() is called.
--- Supported by WezTerm, Kitty, foot, and others.
function M.begin_sync_update()
  term_write "\x1b[?2026h"
end

--- End synchronized update and flush buffered output to screen.
function M.end_sync_update()
  term_write "\x1b[?2026l"
end

-- ============================================================================
-- Questions to the terminal
-- ============================================================================

--- Write `payload` to the terminal and wait for the reply `match` recognizes.
--- Returns what `match` returned, or nil when no UI is attached, Neovim has no
--- `vim.tty.request` (before 0.13), or the terminal stays silent.
---@generic T
---@param payload string
---@param match fun(resp: string): T?
---@return T?
local function ask_terminal(payload, match)
  if #vim.api.nvim_list_uis() == 0 then return nil end
  local ok, tty = pcall(require, "vim.tty")
  if not ok or type(tty) ~= "table" or type(tty.request) ~= "function" then return nil end
  -- Apple Terminal echoes APC payloads it does not know into the buffer.
  if vim.env.TERM_PROGRAM == "Apple_Terminal" then return nil end
  local answer = nil
  pcall(tty.request, payload, { timeout = 200 }, function(resp)
    if type(resp) == "string" then answer = match(resp) end
    return answer ~= nil
  end)
  vim.wait(250, function()
    return answer ~= nil
  end, 5)
  return answer
end

-- ============================================================================
-- Terminal cell size detection via TIOCGWINSZ
-- ============================================================================

local _ffi_declared = false
local function ensure_ffi()
  if _ffi_declared then return end
  _ffi_declared = true
  -- ioctl/winsize are POSIX-only; Windows has no equivalent in MSVCRT.
  if IS_WINDOWS then return end
  ffi.cdef [[
    typedef struct { unsigned short row; unsigned short col; unsigned short xpixel; unsigned short ypixel; } winsize;
    int ioctl(int, unsigned long, ...);
    int open(const char *path, int flags);
    int close(int fd);
  ]]
end

local TIOCGWINSZ = (vim.fn.has "mac" == 1 or vim.fn.has "bsd" == 1) and 0x40087468 or 0x5413

-- The answer to CSI 16t: nil = not asked yet, false = the terminal is silent.
---@type { cell_w: number, cell_h: number }|false|nil
local _reported_cell = nil

--- Ask the terminal for its cell size (CSI 16t). A GUI that speaks the terminal
--- protocols (such as ng) has no TTY to ask, but answers this.
---@return { cell_w: number, cell_h: number }?
local function query_cell_size()
  if _reported_cell == nil then
    _reported_cell = ask_terminal("\x1b[16t", function(resp)
      local h, w = resp:match "^\x1b%[6;(%d+);(%d+)t"
      h, w = tonumber(h), tonumber(w)
      if h and w and h > 0 and w > 0 then return { cell_w = w, cell_h = h } end
    end) or false
    if _reported_cell then
      -- A different font changes the size, so ask again after one.
      vim.api.nvim_create_autocmd({ "VimResized", "OptionSet" }, {
        group = vim.api.nvim_create_augroup("md_render_cell_size", {}),
        callback = function(ev)
          if ev.event == "OptionSet" and ev.match ~= "guifont" then return end
          _reported_cell = nil
          return true
        end,
      })
    end
  end
  return _reported_cell or nil
end

---@return { cell_w: number, cell_h: number }?
function M.get_cell_size()
  if M._test_cell_size then return M._test_cell_size end
  if IS_WINDOWS then return nil end
  ensure_ffi()
  local sz = ffi.new "winsize"
  -- Try stdout (fd 1) first. It is not the terminal after :restart (it may be
  -- /dev/null) nor in a GUI, so ask whatever draws the UI, and only then open
  -- the discovered TTY device.
  if ffi.C.ioctl(1, TIOCGWINSZ, sz) ~= 0 then
    local reported = query_cell_size()
    if reported then return reported end
    local tty = tty_mod.get_tty_path()
    if not tty then return nil end
    local fd = ffi.C.open(tty, 0) -- O_RDONLY
    if fd < 0 then return nil end
    local rc = ffi.C.ioctl(fd, TIOCGWINSZ, sz)
    ffi.C.close(fd)
    if rc ~= 0 then return nil end
  end
  local xpixel, ypixel = sz.xpixel, sz.ypixel
  if xpixel == 0 or ypixel == 0 then
    xpixel = sz.col * 8
    ypixel = sz.row * 16
  end
  return { cell_w = xpixel / sz.col, cell_h = ypixel / sz.row }
end

-- ============================================================================
-- Work already under way
-- ============================================================================

--- Work in flight, keyed by what it will produce.
---
--- The same image is asked for again long before the first request has
--- answered. Rebuilding the content is what does it, and that happens for
--- reasons that have nothing to do with the image: a resize reflows the text
--- (`WinResized` → live rebuild), a fold or an expandable region toggles, and
--- every burst of typing behind the live update in a split does too. Each ask
--- used to start its own work — another JVM for a PlantUML diagram, another
--- browser for a Mermaid one — and for a download, another curl writing over
--- the file the first curl had not finished writing.
---@type table<string, vim.async.Task>
local _in_flight = {}

--- Do `produce` for `key`, or join the run already under way, and answer
--- `callback` either way.
---
--- A task is a value: whoever asks second awaits the first one's rather than
--- starting its own, and both get the same answer. `produce` runs once.
---@param key string what the work will produce, usually the file's path
---@param produce async fun(): ... the work, run only if nobody else is on it
---@param callback fun(...) given whatever `produce` returned, or nothing on failure
local function shared_work(key, produce, callback)
  local task = _in_flight[key]
  if not task then
    task = async.run(produce)
    _in_flight[key] = task
    -- Release the key once the work is done, so a later ask — a retry after a
    -- failure, or a source file that changed — is allowed to try again.
    task:on_complete(function()
      _in_flight[key] = nil
    end)
  end

  async.run(function()
    local answer = vim.F.pack_len(async.pawait(task))
    if answer[1] then
      callback(unpack(answer, 2, answer.n))
    else
      callback(nil)
    end
  end)
end

-- ============================================================================
-- Image dimension detection from file headers
-- ============================================================================

local function read_header(path, n)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read(n)
  f:close()
  return data
end

local function be16(s, o)
  return s:byte(o) * 256 + s:byte(o + 1)
end
local function be32(s, o)
  return s:byte(o) * 16777216 + s:byte(o + 1) * 65536 + s:byte(o + 2) * 256 + s:byte(o + 3)
end
local function le16(s, o)
  return s:byte(o) + s:byte(o + 1) * 256
end
local function le24(s, o)
  return s:byte(o) + s:byte(o + 1) * 256 + s:byte(o + 2) * 65536
end

local function png_dimensions(path)
  local h = read_header(path, 24)
  if not h or #h < 24 or h:sub(1, 4) ~= "\137PNG" then return nil end
  return be32(h, 17), be32(h, 21)
end

local function jpeg_dimensions(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read "*a"
  f:close()
  if not data or #data < 2 or data:byte(1) ~= 0xFF or data:byte(2) ~= 0xD8 then return nil end
  local pos = 3
  while pos < #data - 1 do
    if data:byte(pos) ~= 0xFF then
      pos = pos + 1
      goto continue
    end
    local marker = data:byte(pos + 1)
    if marker >= 0xC0 and marker <= 0xCF and marker ~= 0xC4 and marker ~= 0xC8 then
      if pos + 9 <= #data then return be16(data, pos + 7), be16(data, pos + 5) end
    end
    if pos + 3 <= #data then
      pos = pos + 2 + be16(data, pos + 2)
    else
      break
    end
    ::continue::
  end
  return nil
end

local function webp_dimensions(path)
  local h = read_header(path, 30)
  if not h or #h < 16 or h:sub(1, 4) ~= "RIFF" or h:sub(9, 12) ~= "WEBP" then return nil end
  local chunk_type = h:sub(13, 16)
  if chunk_type == "VP8 " and #h >= 30 then
    if h:byte(24) == 0x9D and h:byte(25) == 0x01 and h:byte(26) == 0x2A then
      return bit.band(le16(h, 27), 0x3FFF), bit.band(le16(h, 29), 0x3FFF)
    end
  elseif chunk_type == "VP8L" and #h >= 26 then
    if h:byte(22) == 0x2F then
      local b = le16(h, 23) + le16(h, 25) * 65536
      return bit.band(b, 0x3FFF) + 1, bit.band(bit.rshift(b, 14), 0x3FFF) + 1
    end
  elseif chunk_type == "VP8X" and #h >= 30 then
    return le24(h, 25) + 1, le24(h, 28) + 1
  end
  return nil
end

local function gif_dimensions(path)
  local h = read_header(path, 10)
  if not h or #h < 10 then return nil end
  if h:sub(1, 3) ~= "GIF" then return nil end
  return le16(h, 7), le16(h, 9)
end

--- Check if a GIF file has multiple frames (is animated).
--- Only reads the first 64KB to avoid loading huge files.
---@param path string
---@return boolean
function M.is_animated_gif(path)
  local h = read_header(path, 6)
  if not h or h:sub(1, 3) ~= "GIF" then return false end
  -- Read first 64KB — enough to find a second Image Descriptor
  local f = io.open(path, "rb")
  if not f then return false end
  local data = f:read(65536)
  f:close()
  if not data then return false end
  local count = 0
  for pos = 1, #data do
    if data:byte(pos) == 0x2C then
      count = count + 1
      if count > 1 then return true end
    end
  end
  return false
end

--- Video file extensions supported for frame extraction
local VIDEO_EXTENSIONS = {
  mp4 = true,
  webm = true,
  mov = true,
  avi = true,
  mkv = true,
  m4v = true,
}

--- Check if a file path points to a video file (by extension).
---@param path string
---@return boolean
function M.is_video_file(path)
  local ext = path:match "%.(%w+)$"
  if not ext then return false end
  return VIDEO_EXTENSIONS[ext:lower()] == true
end

--- Check if a file contains video content by examining magic bytes.
--- Detects MP4 (ftyp), WebM/MKV (EBML), AVI (RIFF+AVI).
---@param path string
---@return boolean
function M.is_video_content(path)
  local h = read_header(path, 12)
  if not h or #h < 8 then return false end
  -- MP4/M4V: bytes 5-8 are "ftyp"
  if h:sub(5, 8) == "ftyp" then return true end
  -- WebM/MKV: starts with EBML header (0x1A45DFA3)
  if h:byte(1) == 0x1A and h:byte(2) == 0x45 and h:byte(3) == 0xDF and h:byte(4) == 0xA3 then return true end
  -- AVI: RIFF....AVI
  if h:sub(1, 4) == "RIFF" and #h >= 12 and h:sub(9, 11) == "AVI" then return true end
  return false
end

--- Get video frame dimensions using ffprobe.
--- Returns the original video dimensions (not the downscaled frame size).
--- Results are cached in memory keyed by path.
---@param path string absolute path to video file
---@return integer? width, integer? height
function M.video_dimensions(path)
  if vim.fn.executable "ffprobe" ~= 1 then return nil, nil end
  local result = vim
    .system({
      "ffprobe",
      "-v",
      "error",
      "-select_streams",
      "v:0",
      "-show_entries",
      "stream=width,height",
      "-of",
      "csv=p=0:s=x",
      path,
    }, { text = true, timeout = 5000 })
    :wait()
  if result.code == 0 and result.stdout then
    local w, h = result.stdout:match "(%d+)x(%d+)"
    if w and h then return tonumber(w), tonumber(h) end
  end
  return nil, nil
end

--- Get video frame dimensions asynchronously using ffprobe.
--- Returns the original video dimensions (not the downscaled frame size).
---@param path string absolute path to video file
---@param callback fun(width: integer?, height: integer?)
function M.video_dimensions_async(path, callback)
  async.run(function()
    -- Use ffprobe to get original video dimensions
    local result = async.system({
      "ffprobe",
      "-v",
      "error",
      "-select_streams",
      "v:0",
      "-show_entries",
      "stream=width,height",
      "-of",
      "csv=p=0:s=x",
      path,
    }, { text = true, timeout = 10000 })
    if result.code == 0 and result.stdout then
      local w, h = result.stdout:match "(%d+)x(%d+)"
      if w and h then
        callback(tonumber(w), tonumber(h))
        return
      end
    end
    callback(nil, nil)
  end)
end

---@param path string
---@return integer? width, integer? height
function M.image_dimensions(path)
  local h = read_header(path, 4)
  if not h then return nil end
  if h:sub(1, 4) == "\137PNG" then return png_dimensions(path) end
  if h:byte(1) == 0xFF and h:byte(2) == 0xD8 then return jpeg_dimensions(path) end
  if h:sub(1, 4) == "RIFF" then return webp_dimensions(path) end
  if h:sub(1, 3) == "GIF" then return gif_dimensions(path) end
  return nil
end

-- ============================================================================
-- Mermaid diagram rendering
-- ============================================================================

--- Get cache directory for rendered mermaid diagrams
---@return string
local function get_mermaid_cache_dir()
  local dir = vim.fn.stdpath "cache" .. "/md-render/mermaid"
  vim.fn.mkdir(dir, "p")
  return dir
end

--- Find the mmdc executable (mermaid CLI).
--- Searches PATH first, then falls back to npx.
---@return string[]? command prefix (e.g. {"mmdc"} or {"npx", "-y", "@mermaid-js/mermaid-cli"})
local _mmdc_cmd = nil
local _mmdc_checked = false

local function find_mmdc()
  if _mmdc_checked then return _mmdc_cmd end
  _mmdc_checked = true
  if vim.fn.executable "mmdc" == 1 then
    _mmdc_cmd = { "mmdc" }
  elseif vim.fn.executable "npx" == 1 then
    _mmdc_cmd = { "npx", "-y", "@mermaid-js/mermaid-cli" }
  end
  return _mmdc_cmd
end

--- How long one mmdc run may take, in milliseconds.
--- Rendering a diagram takes a second or two, but through npx the first run
--- installs mermaid-cli and the headless browser it drives, and so does the
--- first run after mermaid-cli publishes a new version. That took minutes on a
--- normal connection, and cutting it short at 30 seconds left nothing in npx's
--- cache, so every later attempt started the download over and none finished.
---@param cmd_prefix string[]
---@return integer
local function mmdc_timeout(cmd_prefix)
  if cmd_prefix[1] == "npx" then return 600000 end
  return 30000
end

--- Exposed for testing.
---@param cmd_prefix string[]
---@return integer
function M._mmdc_timeout(cmd_prefix)
  return mmdc_timeout(cmd_prefix)
end

--- Say why a diagram did not render. Without this the placeholder text just
--- stays, and nothing tells a timeout from a syntax error in the diagram.
---@param result vim.SystemCompleted
---@param timeout integer
local function notify_mmdc_failure(result, timeout)
  local detail
  if result.code == 124 then
    detail = string.format("timed out after %d seconds", timeout / 1000)
  else
    local lines = {}
    for line in (result.stderr or ""):gmatch "[^\r\n]+" do
      local trimmed = vim.trim(line)
      if trimmed ~= "" then table.insert(lines, trimmed) end
    end
    detail = lines[1] or ("exit code " .. tostring(result.code))
  end
  vim.notify(string.format("md-render: mmdc could not render a Mermaid diagram: %s", detail), vim.log.levels.WARN)
end

--- Exposed for testing.
---@param result vim.SystemCompleted
---@param timeout integer
function M._notify_mmdc_failure(result, timeout)
  notify_mmdc_failure(result, timeout)
end

--- Check if mermaid rendering is available
---@return boolean
function M.has_mmdc()
  return find_mmdc() ~= nil
end

--- Detect whether Neovim is using a dark or light background and return
--- the appropriate mermaid theme name and background color hex string.
---@return string theme, string bg_hex
local function mermaid_theme_args()
  local bg = vim.o.background -- "dark" or "light"
  local hl = vim.api.nvim_get_hl(0, { name = "NormalFloat", link = false })
  if not hl.bg then hl = vim.api.nvim_get_hl(0, { name = "Normal", link = false }) end
  local bg_color = hl.bg
  if bg == "dark" then
    local hex = bg_color and string.format("#%06x", bg_color) or "#1e1e2e"
    return "dark", hex
  else
    local hex = bg_color and string.format("#%06x", bg_color) or "#ffffff"
    return "default", hex
  end
end

--- The `-s` mmdc renders at unless asked otherwise. The zoom view asks for
--- more, so a diagram enlarged to fill the editor is drawn sharp, not blown up.
local MERMAID_DEFAULT_SCALE = 2

M.MERMAID_DEFAULT_SCALE = MERMAID_DEFAULT_SCALE

--- Compute cache path for mermaid source (includes theme and scale in hash).
---@param source string
---@param scale? number defaults to MERMAID_DEFAULT_SCALE
---@return string
local function mermaid_cache_path(source, scale)
  local theme, bg_hex = mermaid_theme_args()
  local key = source .. "|" .. theme .. "|" .. bg_hex
  -- The default scale keeps the key it had before scales existed, so the
  -- diagrams already in the cache stay valid.
  if scale and scale ~= MERMAID_DEFAULT_SCALE then key = key .. "|s" .. scale end
  local hash = vim.fn.sha256(key):sub(1, 16)
  return get_mermaid_cache_dir() .. "/" .. hash .. ".png"
end

--- Build the mmdc command arguments with theme-aware colors.
---@param cmd_prefix string[]
---@param input_path string
---@param output_path string
---@param scale? number defaults to MERMAID_DEFAULT_SCALE
---@return string[]
local function build_mmdc_cmd(cmd_prefix, input_path, output_path, scale)
  local theme, bg_hex = mermaid_theme_args()
  local cmd = vim.list_extend({}, cmd_prefix)
  vim.list_extend(cmd, {
    "-i",
    input_path,
    "-o",
    output_path,
    "-t",
    theme,
    "-b",
    bg_hex,
    "-s",
    tostring(scale or MERMAID_DEFAULT_SCALE),
  })
  return cmd
end

--- Check if a mermaid diagram is already cached (no rendering).
---@param source string mermaid diagram source code
---@param scale? number defaults to MERMAID_DEFAULT_SCALE
---@return string? cached_path
function M.get_mermaid_cached(source, scale)
  local cache_path = mermaid_cache_path(source, scale)
  if vim.fn.filereadable(cache_path) == 1 then return cache_path end
  return nil
end

--- Render mermaid source code to a PNG image (synchronous, cached).
---@param source string mermaid diagram source code
---@return string? png_path
function M.render_mermaid(source)
  local cmd_prefix = find_mmdc()
  if not cmd_prefix then return nil end

  local cache_path = mermaid_cache_path(source)
  if vim.fn.filereadable(cache_path) == 1 then return cache_path end

  local tmp_input = vim.fn.tempname() .. ".mmd"
  local f = io.open(tmp_input, "w")
  if not f then return nil end
  f:write(source)
  f:close()

  local cmd = build_mmdc_cmd(cmd_prefix, tmp_input, cache_path)
  local timeout = mmdc_timeout(cmd_prefix)
  local result = vim.system(cmd, { text = true, timeout = timeout }):wait()
  os.remove(tmp_input)

  if vim.fn.filereadable(cache_path) == 1 then return cache_path end
  notify_mmdc_failure(result, timeout)
  return nil
end

--- Render mermaid source code to a PNG image (asynchronous, cached).
---@param source string mermaid diagram source code
---@param callback fun(png_path: string?)
---@param scale? number defaults to MERMAID_DEFAULT_SCALE
function M.render_mermaid_async(source, callback, scale)
  local cmd_prefix = find_mmdc()
  if not cmd_prefix then
    callback(nil)
    return
  end

  local cache_path = mermaid_cache_path(source, scale)
  if vim.fn.filereadable(cache_path) == 1 then
    callback(cache_path)
    return
  end

  shared_work(cache_path, function()
    local tmp_input = vim.fn.tempname() .. ".mmd"
    local f = io.open(tmp_input, "w")
    if not f then return nil end
    f:write(source)
    f:close()

    local timeout = mmdc_timeout(cmd_prefix)
    local result =
      async.system(build_mmdc_cmd(cmd_prefix, tmp_input, cache_path, scale), { text = true, timeout = timeout })
    os.remove(tmp_input)
    if vim.fn.filereadable(cache_path) == 1 then return cache_path end
    notify_mmdc_failure(result, timeout)
    return nil
  end, callback)
end

-- ============================================================================
-- PlantUML diagram rendering
-- ============================================================================

--- Get cache directory for rendered PlantUML diagrams
---@return string
local function get_plantuml_cache_dir()
  local dir = vim.fn.stdpath "cache" .. "/md-render/plantuml"
  vim.fn.mkdir(dir, "p")
  return dir
end

--- Hex-encode a diagram source for PlantUML's "~h" URL scheme.
--- The server also accepts deflate+custom-base64, but that needs a compression
--- library; the hex scheme trades a longer URL for zero dependencies.
---@param source string
---@return string hex digits, without the "~h" prefix
local function plantuml_encode_hex(source)
  local parts = {}
  for i = 1, #source do
    parts[i] = string.format("%02x", source:byte(i))
  end
  return table.concat(parts)
end

--- Exposed for testing.
---@param source string
---@return string
function M._plantuml_encode_hex(source)
  return plantuml_encode_hex(source)
end

--- Find a local PlantUML renderer.
--- Prefers a `plantuml` wrapper on PATH; otherwise uses `java -jar` only when
--- PLANTUML_JAR explicitly points at a readable jar.
---@return string[]? command prefix
local _plantuml_cmd = nil
local _plantuml_checked = false

local function find_plantuml()
  if _plantuml_checked then return _plantuml_cmd end
  _plantuml_checked = true
  if vim.fn.executable "plantuml" == 1 then
    _plantuml_cmd = { "plantuml" }
  elseif vim.fn.executable "java" == 1 and vim.env.PLANTUML_JAR and vim.fn.filereadable(vim.env.PLANTUML_JAR) == 1 then
    _plantuml_cmd = { "java", "-jar", vim.env.PLANTUML_JAR }
  end
  return _plantuml_cmd
end

--- Check if PlantUML rendering is available, locally or via a configured
--- server. Network availability can't be cheaply probed, so a server plus
--- curl counts as viable without asking whether it answers.
---@return boolean
function M.has_plantuml()
  if find_plantuml() ~= nil then return true end
  return M.config().plantuml_server ~= nil and vim.fn.executable "curl" == 1
end

--- Compute cache path for PlantUML source.
--- Hashes source only: unlike mermaid's -t/-b flags, nothing here varies the
--- output by theme or background.
---@param source string
---@return string
local function plantuml_cache_path(source)
  local hash = vim.fn.sha256(source):sub(1, 16)
  return get_plantuml_cache_dir() .. "/" .. hash .. ".png"
end

--- Check if a PlantUML diagram is already cached (no rendering).
---@param source string PlantUML diagram source code
---@return string? cached_path
function M.get_plantuml_cached(source)
  local cache_path = plantuml_cache_path(source)
  if vim.fn.filereadable(cache_path) == 1 then return cache_path end
  return nil
end

--- Render PlantUML source via a remote HTTP server.
---
--- Only ever reached when the user has named a server: a diagram is the
--- document, and sending it somewhere is not a fallback this plugin will pick
--- on its own. Without a local renderer and without a server, a `plantuml`
--- fence stays a code block — which is what a `mermaid` fence does without
--- `mmdc`.
---@async
---@param source string
---@param cache_path string
---@return string? png_path
local function render_plantuml_remote(source, cache_path)
  local server = M.config().plantuml_server
  if not server or vim.fn.executable "curl" ~= 1 then return nil end
  local url = server:gsub("/+$", "") .. "/png/~h" .. plantuml_encode_hex(source)
  local cmd = { "curl", "-sfL", "--max-time", "15", "--max-filesize", "20000000", "-o", cache_path, url }
  async.system(cmd, { text = true })
  if vim.fn.filereadable(cache_path) == 1 then return cache_path end
  os.remove(cache_path)
  return nil
end

--- Render PlantUML source code to a PNG image (asynchronous, cached).
--- Tries a local renderer first, and falls back to a server only when the user
--- has named one — see `M.setup`.
---@param source string PlantUML diagram source code
---@param callback fun(png_path: string?)
function M.render_plantuml_async(source, callback)
  local cache_path = plantuml_cache_path(source)
  if vim.fn.filereadable(cache_path) == 1 then
    callback(cache_path)
    return
  end

  shared_work(cache_path, function()
    local cmd_prefix = find_plantuml()
    if not cmd_prefix then return render_plantuml_remote(source, cache_path) end

    local cmd = vim.list_extend(vim.list_extend({}, cmd_prefix), { "-tpng", "-pipe" })
    local result = async.system(cmd, { stdin = source, text = false, timeout = 30000 })
    if result.stdout and #result.stdout > 0 then
      local f = io.open(cache_path, "wb")
      if f then
        f:write(result.stdout)
        f:close()
      end
    end
    if vim.fn.filereadable(cache_path) == 1 then return cache_path end
    return render_plantuml_remote(source, cache_path)
  end, callback)
end

--- Check if file is a format the terminal can display directly (no conversion needed)
---@param path string
---@return boolean
function M.is_native_format(path)
  local h = read_header(path, 4)
  if not h then return false end
  -- Only PNG is natively supported by Kitty graphics protocol (f=100).
  -- GIF must be converted to PNG before transmission.
  return h:sub(1, 4) == "\137PNG"
end

-- ============================================================================
-- Kitty Graphics Protocol support detection
-- ============================================================================

local _kitty_supported = nil
local _is_ghostty = nil

-- Mutable module state hoisted here so M.reset_cache() (defined below, before the
-- sections that use these) resolves to the same upvalues. Declaring them only in
-- the later sections left reset_cache() writing to accidental globals instead.
local _convert_cmd = nil
local _convert_checked = false
local _anim_cmd = nil
local _anim_checked = false
local _image_id = 100
local _session_cleared = false
---@type boolean?
local _direct = nil

--- Check if running inside Ghostty terminal.
--- Ghostty does not support t=t (temporary file transfer mode) in Kitty
--- graphics protocol, so we must use t=f and clean up temp files ourselves.
local function is_ghostty()
  if _is_ghostty ~= nil then return _is_ghostty end
  _is_ghostty = vim.env.TERM_PROGRAM == "ghostty" or vim.env.GHOSTTY_RESOURCES_DIR ~= nil
  return _is_ghostty
end

--- Probe with a graphics query (Neovim 0.13+).
--- Returns true when the terminal answered with a Kitty APC response, nil
--- otherwise (silent terminals are "unknown" — caller should fall back to
--- env var heuristics rather than treat silence as a definitive "no").
---@return true?
local function probe_kitty_via_apc()
  -- s=1, v=1 with no payload: the terminal replies "OK" or an error code
  -- without actually drawing anything. The id is required: kitty does not reply
  -- to a query without one, and over SSH there are no env vars to fall back to.
  return ask_terminal("\x1b_Ga=q,i=98,s=1,v=1\x1b\\", function(resp)
    if resp:find("\x1b_G", 1, true) then return true end
  end)
end

function M.supports_kitty()
  if _kitty_supported ~= nil then return _kitty_supported end
  -- Windows lacks the POSIX TTY plumbing (isatty/ttyname/ioctl) this module
  -- relies on, so disable image rendering entirely on Windows.
  if IS_WINDOWS then
    _kitty_supported = false
    return false
  end
  -- Prefer a real APC probe when Neovim provides one (0.13+). A silent
  -- terminal returns nil and we fall through to env var heuristics — only
  -- a positive APC response short-circuits.
  if probe_kitty_via_apc() then
    _kitty_supported = true
    return true
  end
  local term = vim.env.TERM_PROGRAM
  if term then
    local supported = { ["WezTerm"] = true, ["kitty"] = true, ["ghostty"] = true }
    if supported[term] then
      _kitty_supported = true
      return true
    end
  end
  -- Fallback: detect via terminal-specific env vars that Neovim may preserve
  -- even when TERM_PROGRAM is cleared
  if vim.env.KITTY_WINDOW_ID then
    _kitty_supported = true
    return true
  end
  if vim.env.GHOSTTY_RESOURCES_DIR then
    _kitty_supported = true
    return true
  end
  if vim.env.WEZTERM_EXECUTABLE then
    _kitty_supported = true
    return true
  end
  _kitty_supported = false
  return false
end

function M.reset_cache()
  _kitty_supported = nil
  _direct = nil
  _reported_cell = nil
  _is_ghostty = nil
  _session_cleared = false
  _convert_cmd = nil
  _convert_checked = false
  _anim_cmd = nil
  _anim_checked = false
  _plantuml_cmd = nil
  _plantuml_checked = false
  tty_mod.reset()
end

--- Override kitty support detection for testing.
---@param val boolean?
function M._set_kitty_supported(val)
  _kitty_supported = val
end

--- Reset image ID counter for testing.
function M._reset_image_id()
  _image_id = 100
end

-- ============================================================================
-- URL detection and download with cache
-- ============================================================================

--- Custom download function for authenticated or special URL handling.
--- Signature: fn(url, output_path, callback) -> handled
---   - url: the image URL to download
---   - output_path: absolute path where the image file should be saved
---   - callback: fun(ok: boolean) — call with true on success, false on failure
---   - return true if this function handles the URL (callback will be called later)
---   - return false to fall back to the default curl downloader
---@type fun(url: string, output_path: string, callback: fun(ok: boolean)): boolean
local _custom_download_fn = nil

--- Register a custom download function for URL images.
--- The function is called before the default curl downloader. If it returns
--- true, it is expected to handle the download and call the callback. If it
--- returns false, the default curl-based downloader is used as a fallback.
---@param fn fun(url: string, output_path: string, callback: fun(ok: boolean)): boolean
function M.set_download_fn(fn)
  _custom_download_fn = fn
end

--- Check if a string is an HTTP(S) URL
---@param s string
---@return boolean
function M.is_url(s)
  return s:match "^https?://" ~= nil
end

--- URLs that are badges or tiny icons — not worth displaying as block images
local BADGE_PATTERNS = {
  "img%.shields%.io",
  "badge%.fury%.io",
  "badgen%.net",
  "badges%.gitter%.im",
  "coveralls%.io/repos",
  "travis%-ci%.org",
  "ci%.appveyor%.com",
  "codecov%.io",
  "scan%.coverity%.com",
  "repology%.org/badge",
  "badges%.debian%.net",
  "github%.com/.*badge",
  "github%.com/.*/workflows/.*/badge",
  "img%.shields%.io",
  "flat%-square",
  "for%-the%-badge",
}

--- Check if a URL looks like a badge/shield image
---@param url string
---@return boolean
function M.is_badge_url(url)
  for _, pat in ipairs(BADGE_PATTERNS) do
    if url:match(pat) then return true end
  end
  return false
end

-- In-memory cache: URL -> local file path
local _url_cache = {}

--- Why the last download of a URL failed, for the placeholder to say so.
---
--- Set when a download fails and cleared when one succeeds. It lives for the
--- session: a rebuild reads it to show the reason instead of "Loading image...",
--- and the image code reads it to keep from fetching a URL that has just
--- failed every time the content is rebuilt.
---@type table<string, string>
local _url_errors = {}

--- Why the last download of `url` failed, or nil if it did not.
---@param url string
---@return string?
function M.get_download_error(url)
  return _url_errors[url]
end

--- Short reasons for the curl exit codes a download is likely to end with.
--- Exit 22 (an HTTP error) is reported with the status code instead.
local CURL_ERRORS = {
  [6] = "could not resolve host",
  [7] = "could not connect",
  [28] = "timed out",
  [35] = "SSL error",
  [47] = "too many redirects",
  [52] = "empty reply",
  [56] = "connection reset",
  [60] = "SSL certificate problem",
  [63] = "file too large",
}

--- Say why curl failed, from its exit code and the `%{http_code}` it printed.
---@param result vim.SystemCompleted
---@return string
local function curl_error(result)
  local status = tonumber(vim.trim(result.stdout or ""))
  if status and status >= 400 then return ("HTTP %d"):format(status) end
  return CURL_ERRORS[result.code] or ("curl exit %d"):format(result.code)
end

--- Run curl for a download and say why it failed, if it did.
---@async
---@param cmd string[] curl and its arguments; `-w %{http_code}` is added
---@return string? error nil when curl succeeded
local function run_curl(cmd)
  local full = vim.list_extend({ cmd[1], "-w", "%{http_code}" }, cmd, 2)
  local result = async.system(full, { text = true })
  if result.code == 0 then return nil end
  return curl_error(result)
end

--- Remember how a download of `url` ended, and pass the path on.
---@param url string
---@param path string?
---@param err string? why it failed; a default is used when `path` is nil
---@return string?
local function settle_download(url, path, err)
  _url_errors[url] = not path and (err or "download failed") or nil
  return path
end

--- Get cache directory for downloaded images
---@return string
local function get_cache_dir()
  local dir = vim.fn.stdpath "cache" .. "/md-render/images"
  vim.fn.mkdir(dir, "p")
  return dir
end

--- Generate a cache filename from a URL
---@param url string
---@return string
local function url_to_cache_path(url)
  -- Use a hash of the URL as filename, preserve extension
  local hash = vim.fn.sha256(url):sub(1, 16)
  local ext = url:match "%.(%w+)$" or "png"
  -- Clean extension (remove query params)
  ext = ext:match "^(%w+)" or "png"
  return get_cache_dir() .. "/" .. hash .. "." .. ext
end

--- Check if a URL is already cached (in-memory or on disk).
---@param url string
---@return string? cached_path
function M.get_cached(url)
  if _url_cache[url] and vim.fn.filereadable(_url_cache[url]) == 1 then
    -- Validate cached file is a recognized image or video format
    if M.image_dimensions(_url_cache[url]) or M.is_video_content(_url_cache[url]) then return _url_cache[url] end
    -- Stale/corrupt cache entry: remove file and clear in-memory cache
    os.remove(_url_cache[url])
    _url_cache[url] = nil
    return nil
  end
  local cache_path = url_to_cache_path(url)
  if vim.fn.filereadable(cache_path) == 1 then
    -- Validate cached file is a recognized image or video format
    if M.image_dimensions(cache_path) or M.is_video_content(cache_path) then
      _url_cache[url] = cache_path
      return cache_path
    end
    -- Stale/corrupt cache file: remove it
    os.remove(cache_path)
    return nil
  end
  -- Try video extensions (file may have been renamed by finalize_download)
  local hash = cache_path:match "/([^/]+)%.[^.]+$"
  if hash then
    for _, ext in ipairs { "mp4", "webm", "avi" } do
      local alt_path = get_cache_dir() .. "/" .. hash .. "." .. ext
      if vim.fn.filereadable(alt_path) == 1 and M.is_video_content(alt_path) then
        _url_cache[url] = alt_path
        return alt_path
      end
    end
  end
  return nil
end

--- Detect video format from magic bytes and return the correct extension.
---@param path string
---@return string? ext  "mp4", "webm", or "avi"
local function detect_video_ext(path)
  local h = read_header(path, 12)
  if not h or #h < 8 then return nil end
  if h:sub(5, 8) == "ftyp" then return "mp4" end
  if h:byte(1) == 0x1A and h:byte(2) == 0x45 and h:byte(3) == 0xDF and h:byte(4) == 0xA3 then return "webm" end
  if h:sub(1, 4) == "RIFF" and #h >= 12 and h:sub(9, 11) == "AVI" then return "avi" end
  return nil
end

--- Validate a downloaded file and update cache.
--- If the file is video with a wrong extension, rename it to the correct one.
---@param url string
---@param cache_path string
---@return string? path  nil when the download is not usable
local function finalize_download(url, cache_path)
  if vim.fn.filereadable(cache_path) == 1 then
    if M.image_dimensions(cache_path) then
      _url_cache[url] = cache_path
      return cache_path
    end
    -- Check if it's a video with wrong extension
    local video_ext = detect_video_ext(cache_path)
    if video_ext then
      local current_ext = cache_path:match "%.(%w+)$"
      if current_ext and current_ext ~= video_ext then
        local correct_path = cache_path:gsub("%." .. current_ext .. "$", "." .. video_ext)
        os.rename(cache_path, correct_path)
        cache_path = correct_path
      end
      _url_cache[url] = cache_path
      return cache_path
    end
  end
  os.remove(cache_path)
  return nil
end

--- Offer the download to the user's `set_download_fn`, if one is registered.
---
--- That function answers twice: it returns whether it took the job, and calls
--- back with the outcome if it did. A user's function is free to call back
--- before it returns, so reading `taken` after the await is only sound because
--- `vim.async` queues the resume rather than running it from inside the
--- callback. 0.12's `vim._async` did resume inline, which is one of the reasons
--- the plugin carries a copy of `vim.async` for it.
---@async
---@param url string
---@param cache_path string
---@return boolean taken  whether the user's function took the job
---@return boolean ok  what it reported; meaningless when `taken` is false
local function custom_download(url, cache_path)
  if not _custom_download_fn then return false, false end
  local taken = false
  local ok = async.await(1, function(callback)
    taken = _custom_download_fn(url, cache_path, callback)
    if not taken then callback(false) end
  end)
  return taken, ok
end

--- Download a URL to a local file asynchronously.
---@param url string
---@param callback fun(path: string?)  called with local path on success, nil on failure
function M.download_async(url, callback)
  if M.is_badge_url(url) then
    callback(nil)
    return
  end

  local cached = M.get_cached(url)
  if cached then
    callback(cached)
    return
  end

  local cache_path = url_to_cache_path(url)

  shared_work(cache_path, function()
    -- Try custom download function first (e.g. for authenticated GitHub Enterprise URLs)
    local taken, ok = custom_download(url, cache_path)
    if taken then
      if not ok then return settle_download(url, nil) end
      return settle_download(url, finalize_download(url, cache_path), "not an image")
    end

    -- Default: download with curl
    local cmd = { "curl", "-sfL", "--max-time", "10", "--max-filesize", "20000000", "-o", cache_path, url }
    local err = run_curl(cmd)
    if err then
      os.remove(cache_path)
      return settle_download(url, nil, err)
    end
    -- A page served instead of the image (a login form, say) arrives as 200.
    return settle_download(url, finalize_download(url, cache_path), "not an image")
  end, callback)
end

--- Check if a video URL is already cached (in-memory or on disk).
--- Unlike get_cached(), this does not validate with image_dimensions().
---@param url string
---@return string? cached_path
function M.get_video_cached(url)
  if _url_cache[url] and vim.fn.filereadable(_url_cache[url]) == 1 then return _url_cache[url] end
  local cache_path = url_to_cache_path(url)
  if vim.fn.filereadable(cache_path) == 1 then
    _url_cache[url] = cache_path
    return cache_path
  end
  return nil
end

--- Download a video URL to a local file asynchronously.
--- Unlike download_async(), this uses larger limits and skips image_dimensions validation.
---@param url string
---@param callback fun(path: string?)  called with local path on success, nil on failure
function M.download_video_async(url, callback)
  local cached = M.get_video_cached(url)
  if cached then
    callback(cached)
    return
  end

  local cache_path = url_to_cache_path(url)

  --- Both paths below accept the download on the same terms.
  ---@param arrived boolean
  ---@return string?
  local function settle(arrived)
    if arrived and vim.fn.filereadable(cache_path) == 1 then
      _url_cache[url] = cache_path
      return cache_path
    end
    os.remove(cache_path)
    return nil
  end

  shared_work(cache_path, function()
    -- Try custom download function first (e.g. for authenticated GitHub Enterprise URLs)
    local taken, ok = custom_download(url, cache_path)
    if taken then return settle_download(url, settle(ok)) end

    -- Default: download with curl (larger limits for video)
    local cmd = { "curl", "-sfL", "--max-time", "30", "--max-filesize", "104857600", "-o", cache_path, url }
    local err = run_curl(cmd)
    return settle_download(url, settle(err == nil), err)
  end, callback)
end

--- Resolve an image source to a local file path (cache-only for URLs).
--- For URLs: returns cached path or nil (no download).
--- For local files: resolves path immediately.
---@param src string  image source (URL or path)
---@param base_dir? string  base directory for resolving relative paths
---@return string? resolved_path
function M.resolve(src, base_dir)
  if M.is_url(src) then
    if M.is_badge_url(src) then return nil end
    return M.get_cached(src)
  end

  local resolved = vim.fn.expand(src)
  if resolved:sub(1, 1) ~= "/" and base_dir then resolved = base_dir .. "/" .. resolved end

  if vim.fn.filereadable(resolved) == 1 then return resolved end

  -- Fallback: try Obsidian vault resolution
  if base_dir then
    local obsidian = require "md-render.obsidian"
    local vault_resolved = obsidian.resolve(src, base_dir)
    if vault_resolved then return vault_resolved end
  end

  return nil
end

-- ============================================================================
-- Image conversion tool detection
-- ============================================================================

--- Detect the best available tool for static image conversion (JPEG/WebP → PNG).
--- Priority: sips (macOS) → ffmpeg → magick
---@return string? tool  "sips", "ffmpeg", or "magick"
local function find_convert_tool()
  if _convert_checked then return _convert_cmd end
  _convert_checked = true
  if vim.fn.has "mac" == 1 and vim.fn.executable "sips" == 1 then
    _convert_cmd = "sips"
  elseif vim.fn.executable "ffmpeg" == 1 then
    _convert_cmd = "ffmpeg"
  elseif vim.fn.executable "magick" == 1 then
    _convert_cmd = "magick"
  end
  return _convert_cmd
end

--- Detect the best available tool for animated GIF frame extraction.
--- Priority: ffmpeg → magick
---@return string? tool  "ffmpeg" or "magick"
local function find_anim_tool()
  if _anim_checked then return _anim_cmd end
  _anim_checked = true
  if vim.fn.executable "ffmpeg" == 1 then
    _anim_cmd = "ffmpeg"
  elseif vim.fn.executable "magick" == 1 then
    _anim_cmd = "magick"
  end
  return _anim_cmd
end

--- Maximum dimension (in pixels) for converted PNG output.
--- Larger source images are downscaled to fit within this bound.
local MAX_CONVERT_DIM = 2000

--- Build a command to convert a static image to PNG with resize.
---@param tool string  "sips", "ffmpeg", or "magick"
---@param src string  input file path
---@param dst string  output PNG path
---@return string[]
local function build_convert_cmd(tool, src, dst)
  local dim = tostring(MAX_CONVERT_DIM)
  if tool == "sips" then
    -- -Z resizes only if the image is larger than the specified dimension
    return { "sips", "-s", "format", "png", "-Z", dim, src, "--out", dst }
  elseif tool == "ffmpeg" then
    -- scale filter with force_original_aspect_ratio keeps aspect ratio;
    -- -vframes 1 ensures only one frame for static images
    return {
      "ffmpeg",
      "-y",
      "-i",
      src,
      "-vframes",
      "1",
      "-vf",
      "scale='min(" .. dim .. ",iw)':'min(" .. dim .. ",ih)':force_original_aspect_ratio=decrease",
      dst,
    }
  else
    return { "magick", src, "-resize", dim .. "x" .. dim .. ">", dst }
  end
end

-- ============================================================================
-- Image conversion
-- ============================================================================

--- Get cache directory for converted PNGs (JPEG/WebP → PNG).
---@return string
local function get_converted_cache_dir()
  local dir = vim.fn.stdpath "cache" .. "/md-render/converted"
  vim.fn.mkdir(dir, "p")
  return dir
end

--- Build a stable cache path for a converted PNG.
--- Includes mtime so updates to the source invalidate the cache automatically,
--- and MAX_CONVERT_DIM so changing the resize bound creates a separate entry.
---@param src_path string  absolute path to the source image
---@return string? cache_path  nil if mtime cannot be read
local function get_converted_cache_path(src_path)
  local mtime = vim.fn.getftime(src_path)
  if mtime < 0 then return nil end
  local hash = vim.fn.sha256(src_path):sub(1, 16)
  return string.format("%s/%s_%d_%d.png", get_converted_cache_dir(), hash, mtime, MAX_CONVERT_DIM)
end

--- Atomically install a freshly converted PNG into the cache.
--- Renames tmp → cache_path; on collision (race), keeps the existing cache file.
---@param tmp string
---@param cache_path string
---@return boolean ok
local function install_to_cache(tmp, cache_path)
  if vim.fn.filereadable(cache_path) == 1 then
    os.remove(tmp)
    return true
  end
  local ok = uv.fs_rename(tmp, cache_path)
  if not ok then
    -- Rename failed (e.g. cross-device); fall back to copy + unlink
    local data
    local f = io.open(tmp, "rb")
    if f then
      data = f:read "*a"
      f:close()
    end
    if not data then return false end
    local out = io.open(cache_path, "wb")
    if not out then return false end
    out:write(data)
    out:close()
    os.remove(tmp)
  end
  return true
end

--- Ensure image is in a format the terminal can display natively (synchronous).
--- PNG and GIF are passed through. JPEG/WebP are converted to PNG and cached
--- on disk so subsequent calls for the same source skip re-conversion.
---@param path string
---@return string? png_path, boolean is_temp
function M.ensure_png(path)
  if M.is_native_format(path) then return path, false end
  local tool = find_convert_tool()
  if not tool then return nil, false end
  local cache_path = get_converted_cache_path(path)
  if cache_path and vim.fn.filereadable(cache_path) == 1 then return cache_path, false end
  local tmp = vim.fn.tempname() .. ".png"
  local result = vim.system(build_convert_cmd(tool, path, tmp), { text = true }):wait()
  if result.code ~= 0 then return nil, false end
  if cache_path and install_to_cache(tmp, cache_path) then return cache_path, false end
  return tmp, true
end

--- Ensure image is in a native format (asynchronous).
---@param path string
---@param callback fun(png_path: string?, is_temp: boolean)
function M.ensure_png_async(path, callback)
  if M.is_native_format(path) then
    callback(path, false)
    return
  end
  local tool = find_convert_tool()
  if not tool then
    callback(nil, false)
    return
  end
  local cache_path = get_converted_cache_path(path)
  if cache_path and vim.fn.filereadable(cache_path) == 1 then
    callback(cache_path, false)
    return
  end
  local tmp = vim.fn.tempname() .. ".png"
  async.run(function()
    if async.system(build_convert_cmd(tool, path, tmp), { text = true }).code ~= 0 then
      callback(nil, false)
      return
    end
    if cache_path and install_to_cache(tmp, cache_path) then
      callback(cache_path, false)
    else
      callback(tmp, true)
    end
  end)
end

--- Choose the rounding direction (floor vs ceil) for the dependent dimension
--- that best preserves the original pixel aspect ratio.
---@param fixed_cells integer  the already-determined cell count (cols or rows)
---@param fixed_cell_px number  pixel size of the fixed dimension's cell
---@param dep_px number  target pixel size of the dependent dimension
---@param dep_cell_px number  pixel size of the dependent dimension's cell
---@param dep_max integer  upper bound for the dependent cell count
---@param img_w integer  original image width
---@param img_h integer  original image height
---@param fixed_is_cols boolean  true when fixed dimension is columns
---@return integer
local function best_round(fixed_cells, fixed_cell_px, dep_px, dep_cell_px, dep_max, img_w, img_h, fixed_is_cols)
  local r_floor = math.max(1, math.floor(dep_px / dep_cell_px))
  local r_ceil = math.min(dep_max, math.ceil(dep_px / dep_cell_px))
  if r_floor == r_ceil then return r_floor end
  local target = img_w / img_h
  local fl_ratio, cl_ratio
  if fixed_is_cols then
    fl_ratio = (fixed_cells * fixed_cell_px) / (r_floor * dep_cell_px)
    cl_ratio = (fixed_cells * fixed_cell_px) / (r_ceil * dep_cell_px)
  else
    fl_ratio = (r_floor * dep_cell_px) / (fixed_cells * fixed_cell_px)
    cl_ratio = (r_ceil * dep_cell_px) / (fixed_cells * fixed_cell_px)
  end
  if math.abs(fl_ratio - target) <= math.abs(cl_ratio - target) then return r_floor end
  return r_ceil
end

---@param img_w integer
---@param img_h integer
---@param max_cols integer
---@param max_rows integer
---@param allow_upscale? boolean fill the bounds even if that enlarges the image
---@return integer cols, integer rows
function M.calc_display_size(img_w, img_h, max_cols, max_rows, allow_upscale)
  local cell = M.get_cell_size()
  if not cell then return math.min(20, max_cols), math.min(10, max_rows) end

  -- Work in pixel space to minimize aspect-ratio distortion from rounding.
  local max_w = max_cols * cell.cell_w
  local max_h = max_rows * cell.cell_h

  -- Scale to fit within bounds. Only the zoom view enlarges: in the document an
  -- image is never drawn bigger than the file.
  local scale = math.min(max_w / img_w, max_h / img_h)
  if not allow_upscale then scale = math.min(scale, 1.0) end

  local pixel_w = img_w * scale
  local pixel_h = img_h * scale

  -- Determine the constraining dimension and compute the other
  -- with optimal rounding to best preserve the aspect ratio.
  local cols, rows
  if max_w / img_w <= max_h / img_h then
    -- Width-constrained: fix cols, compute rows
    cols = math.min(max_cols, math.ceil(pixel_w / cell.cell_w))
    rows = best_round(cols, cell.cell_w, pixel_h, cell.cell_h, max_rows, img_w, img_h, true)
  else
    -- Height-constrained: fix rows, compute cols
    rows = math.min(max_rows, math.ceil(pixel_h / cell.cell_h))
    cols = best_round(rows, cell.cell_h, pixel_w, cell.cell_w, max_cols, img_w, img_h, false)
  end

  return math.max(1, cols), math.max(1, rows)
end

-- ============================================================================
-- Two-phase image display: transmit + put
-- ============================================================================

-- The protocol's limit on the payload of one direct (t=d) escape sequence.
local CHUNK_SIZE = 4096

--- Whether image data has to be sent through the terminal instead of having it
--- open the file.
---
--- Sending a path is much cheaper, so that is the default. Not every terminal
--- can take one: ng does not implement it, and over SSH the file is on another
--- machine. Ask once with a query that names a real file, and only believe an
--- error: a silent terminal gets paths, as before.
---@return boolean
local function needs_direct()
  if _direct ~= nil then return _direct end
  _direct = false
  local probe = get_cache_dir() .. "/probe.rgb"
  local f = io.open(probe, "wb")
  if not f then return _direct end
  f:write "\0\0\0" -- one RGB pixel
  f:close()
  local query = string.format("\x1b_Ga=q,f=24,s=1,v=1,t=f,i=99;%s\x1b\\", vim.base64.encode(probe))
  local status = ask_terminal(query, function(resp)
    return resp:match "^\x1b_Gi=99;([^\x1b]*)"
  end)
  os.remove(probe)
  _direct = status ~= nil and status ~= "OK"
  return _direct
end

--- Override the transmission medium for testing.
---@param val boolean?
function M._set_direct(val)
  _direct = val
end

--- Build the escape sequence(s) that hand a PNG file to the terminal. Every
--- transmission goes through here.
---@param control string control keys, without the medium (`t`)
---@param path string PNG file
---@param medium "f"|"t" how to pass the path when the terminal can open it
---@return string
local function transmission(control, path, medium)
  if not needs_direct() then
    return string.format("\x1b_G%s,t=%s;%s\x1b\\", control, medium, vim.base64.encode(path))
  end
  local f = io.open(path, "rb")
  if not f then return "" end
  local data = vim.base64.encode(f:read "*a")
  f:close()
  -- With t=t the terminal deletes the file; here nobody else will.
  if medium == "t" then os.remove(path) end
  local out = {}
  for first = 1, math.max(#data, 1), CHUNK_SIZE do
    local last = first + CHUNK_SIZE - 1
    -- Only the first chunk carries the control keys.
    local keys = first == 1 and control .. ",t=d" or "q=2"
    out[#out + 1] = string.format("\x1b_G%s,m=%d;%s\x1b\\", keys, last < #data and 1 or 0, data:sub(first, last))
  end
  return table.concat(out)
end

local _image_paths = {} -- image_id → file path (for Ghostty a=T workaround)
local _temp_image_paths = {} -- image_id → true for temp files that need cleanup

--- Transmit image data to terminal (store without displaying).
--- The image can then be displayed cheaply with put_image().
---@param path string absolute path to image file
---@return integer? image_id
function M.transmit_image(path)
  if not M.supports_kitty() then return nil end

  local png_path, is_temp = M.ensure_png(path)
  if not png_path then return nil end

  _image_id = _image_id + 1
  local id = _image_id

  -- Ghostty does not support t=t; always use t=f and delete temp files ourselves
  local t = (is_temp and not is_ghostty()) and "t" or "f"

  -- a=t: transmit and store, q=2: suppress all responses
  term_write(transmission(string.format("a=t,f=100,i=%d,q=2", id), png_path, t))

  if is_temp and is_ghostty() then
    -- Ghostty uses a=T (re-reads the file on each placement), so keep temp
    -- files alive until the image is deleted.  Mark for deferred cleanup.
    _temp_image_paths[id] = true
  end

  _image_paths[id] = png_path
  return id
end

local MAX_ANIM_FRAMES = 300 -- max frames to extract (= 60 seconds at 5 fps)

--- Build a command to count frames in an animated GIF.
---@param tool string  "ffmpeg" or "magick"
---@param path string  GIF file path
---@return string[] cmd
local function build_frame_count_cmd(tool, path)
  if tool == "ffmpeg" then
    return {
      "ffprobe",
      "-v",
      "error",
      "-count_frames",
      "-select_streams",
      "v:0",
      "-show_entries",
      "stream=nb_read_frames",
      "-of",
      "csv=p=0",
      path,
    }
  else
    return { "magick", "identify", "-format", "%n\n", path }
  end
end

--- Report a frame-extraction failure once per distinct error.
---
--- Both extraction paths otherwise just drop the frames and return nil, which
--- leaves the placeholder reading "Loading video..." with nothing to explain
--- why. A removed FFmpeg option looked exactly like a slow download.
---@param tool string
---@param result vim.SystemCompleted
local function warn_extract_failed(tool, result)
  -- Keep the last couple of non-empty stderr lines. FFmpeg prints its banner
  -- and build configuration first, and splits the reason across two lines
  -- ("Unrecognized option 'vsync'." / "Error splitting the argument list: ..."),
  -- so one line is rarely the whole story. Anchoring a `$` match on the raw
  -- output silently matches nothing, because stderr ends with a newline.
  local lines = {}
  for line in (result.stderr or ""):gmatch "[^\r\n]+" do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then table.insert(lines, trimmed) end
  end
  local detail = table.concat(vim.list_slice(lines, math.max(1, #lines - 1)), " / ")
  if detail == "" then detail = "exit code " .. tostring(result.code) end
  vim.notify_once(
    string.format("md-render: %s could not extract video/animation frames: %s", tool, detail),
    vim.log.levels.WARN
  )
end

--- Build a command to extract frames from an animated GIF.
---@param tool string  "ffmpeg" or "magick"
---@param path string  GIF file path
---@param cache_dir string  output directory
---@param total_frames integer  total number of frames
---@return string[] cmd
local function build_frame_extract_cmd(tool, path, cache_dir, total_frames)
  if tool == "ffmpeg" then
    local vf_parts = {}
    -- Convert to display frame rate (5 fps matches the 200 ms animation timer)
    table.insert(vf_parts, "fps=5")
    table.insert(vf_parts, "scale='min(400,iw)':'min(400,ih)':force_original_aspect_ratio=decrease")
    -- No `-vsync` / `-fps_mode`: the `fps` filter above already resamples to a
    -- constant rate, so the mode is redundant, and neither spelling works on
    -- every FFmpeg. `-vsync` was deprecated in 2022 (5.1 added `-fps_mode` as
    -- its replacement) and finally removed in 9.0; `-fps_mode` in turn does
    -- not exist before 5.1. Passing an option the local FFmpeg does not know
    -- makes it exit before decoding anything ("Unrecognized option 'vsync'"),
    -- which surfaced as videos and animated GIFs stuck on "Loading video..."
    -- forever. Omitting both is the only spelling valid across all versions.
    return {
      "ffmpeg",
      "-y",
      "-i",
      path,
      "-vf",
      table.concat(vf_parts, ","),
      "-frames:v",
      tostring(MAX_ANIM_FRAMES),
      cache_dir .. "/frame_%04d.png",
    }
  else
    local cmd = { "magick", path, "-coalesce" }
    if total_frames > MAX_ANIM_FRAMES then
      local step = math.ceil(total_frames / MAX_ANIM_FRAMES)
      local delete = {}
      for i = 0, total_frames - 1 do
        if i % step ~= 0 then table.insert(delete, tostring(i)) end
      end
      if #delete > 0 then
        table.insert(cmd, "-delete")
        table.insert(cmd, table.concat(delete, ","))
      end
    end
    table.insert(cmd, "-resize")
    table.insert(cmd, "800x800>")
    table.insert(cmd, cache_dir .. "/frame_%04d.png")
    return cmd
  end
end

M._build_frame_extract_cmd = build_frame_extract_cmd -- exposed for testing

-- Forward declarations: these helpers are defined further down but are already
-- referenced by M.transmit_animated below. Without this, the calls would resolve
-- to (nil) globals instead of the locals.
local get_frames_cache_dir
local get_cached_frames

--- Extract frames from an animated GIF and transmit each as a separate image.
--- Large GIFs are resized and frames are sampled to stay under MAX_ANIM_FRAMES.
--- Extracted frames are cached on disk for fast subsequent loads.
--- Returns array of frame IDs and nil (frames are cached, not temporary).
---@param path string absolute path to animated GIF
---@return integer[]? frame_ids
---@return string? tmp_dir  always nil (frames persist in cache)
---@return integer? frame_w  actual width of transmitted frame PNGs
---@return integer? frame_h  actual height of transmitted frame PNGs
function M.transmit_animated(path)
  if not M.supports_kitty() then return nil end

  local anim_tool = find_anim_tool()
  if not anim_tool then return nil end

  local cache_dir = get_frames_cache_dir(path)

  -- Check frame cache first
  local cached = get_cached_frames(path, cache_dir)
  if not cached then
    -- Count total frames first
    local count_result = vim.system(build_frame_count_cmd(anim_tool, path), { text = true }):wait()
    local total_frames = 1
    if count_result.code == 0 and count_result.stdout then
      total_frames = tonumber(count_result.stdout:match "%d+") or 1
    end

    vim.fn.mkdir(cache_dir, "p")

    local cmd = build_frame_extract_cmd(anim_tool, path, cache_dir, total_frames)
    local result = vim.system(cmd, { text = true, timeout = 30000 }):wait()

    if result.code ~= 0 then
      warn_extract_failed(anim_tool, result)
      vim.fn.delete(cache_dir, "rf")
      return nil
    end

    cached = vim.fn.glob(cache_dir .. "/frame_*.png", false, true)
    table.sort(cached)
    if #cached == 0 then
      vim.fn.delete(cache_dir, "rf")
      return nil
    end
  end

  -- Read actual frame dimensions (may differ from original GIF due to resize)
  local frame_w, frame_h = M.image_dimensions(cached[1])

  local frame_ids = {}
  for _, frame_path in ipairs(cached) do
    _image_id = _image_id + 1
    local id = _image_id
    term_write(transmission(string.format("a=t,f=100,i=%d,q=2", id), frame_path, "f"))
    _image_paths[id] = frame_path
    table.insert(frame_ids, id)
  end

  -- Frames are in persistent cache, not a tmp_dir
  return frame_ids, nil, frame_w, frame_h
end

--- Transmit image asynchronously (converts to PNG if needed, then transmits).
--- When the image is converted (e.g. JPEG→PNG with resize), the callback
--- receives the actual transmitted image dimensions so callers can update
--- their source rectangle parameters accordingly.
---@param path string absolute path to image file
---@param callback fun(image_id: integer?, tx_w: integer?, tx_h: integer?)
function M.transmit_image_async(path, callback)
  if not M.supports_kitty() then
    callback(nil)
    return
  end
  M.ensure_png_async(path, function(png_path, is_temp)
    if not png_path then
      callback(nil)
      return
    end
    _image_id = _image_id + 1
    local id = _image_id
    -- Read the size first: a temporary file may be gone once it is transmitted.
    local png_w, png_h = M.image_dimensions(png_path)
    -- Ghostty does not support t=t; always use t=f and delete temp files ourselves
    local t = (is_temp and not is_ghostty()) and "t" or "f"
    term_write(transmission(string.format("a=t,f=100,i=%d,q=2", id), png_path, t))
    if is_temp and is_ghostty() then _temp_image_paths[id] = true end
    _image_paths[id] = png_path
    -- Return actual transmitted dimensions when the converted PNG differs from
    -- the source (conversion may have resized, e.g. large JPEG → 2000px PNG).
    -- Cached PNGs are not "temp" but their dimensions still differ from the
    -- source, so callers must use these to compute correct source rectangles.
    local tx_w, tx_h
    if png_path ~= path then
      tx_w, tx_h = png_w, png_h
    end
    callback(id, tx_w, tx_h)
  end)
end

--- Get persistent cache directory for extracted GIF frames.
--- Uses a hash of the source path to create a stable directory name.
---@param gif_path string
---@return string
function get_frames_cache_dir(gif_path)
  local hash = vim.fn.sha256(gif_path):sub(1, 16)
  local dir = get_cache_dir() .. "/frames_" .. hash
  return dir
end

--- Check if cached frames are still valid (exist and are newer than source GIF).
---@param gif_path string
---@param cache_dir string
---@return string[]?  sorted list of frame PNG paths, or nil if cache miss
function get_cached_frames(gif_path, cache_dir)
  local frames = vim.fn.glob(cache_dir .. "/frame_*.png", false, true)
  if #frames == 0 then return nil end
  table.sort(frames)
  -- Invalidate if source GIF is newer than cached frames
  local gif_mtime = vim.fn.getftime(gif_path)
  local frame_mtime = vim.fn.getftime(frames[1])
  if gif_mtime > frame_mtime then
    vim.fn.delete(cache_dir, "rf")
    return nil
  end
  return frames
end

--- Extract GIF frames and transmit asynchronously.
--- Large GIFs are sampled down to MAX_ANIM_FRAMES.
--- Extracted frames are cached on disk for fast subsequent loads.
---@param path string absolute path to animated GIF
---@param callback fun(frame_ids: integer[]?, tmp_dir: string?, frame_w: integer?, frame_h: integer?)
function M.transmit_animated_async(path, callback)
  if not M.supports_kitty() then
    callback(nil)
    return
  end

  local anim_tool = find_anim_tool()
  if not anim_tool then
    callback(nil)
    return
  end

  local cache_dir = get_frames_cache_dir(path)

  --- Transmit pre-extracted frames.
  --- Sends frames in small batches (BATCH_SIZE), yielding to the event loop
  --- between batches so Neovim stays responsive while the terminal processes
  --- the image data. Returns once the first batch is out, so the animation can
  --- start on the frames that are already there while the rest keep arriving.
  ---@async
  ---@param frames string[]
  ---@return integer[] frame_ids, nil tmp_dir, integer? frame_w, integer? frame_h
  local function transmit_frames(frames)
    local frame_w, frame_h = M.image_dimensions(frames[1])
    local total = #frames
    local BATCH_SIZE = 10

    -- Pre-allocate all frame IDs so the caller receives the full list
    local all_ids = {}
    for i = 1, total do
      _image_id = _image_id + 1
      all_ids[i] = _image_id
    end

    ---@param first integer
    ---@return integer last  index of the last frame sent
    local function send_batch(first)
      local last = math.min(first + BATCH_SIZE - 1, total)
      M.begin_batch()
      for i = first, last do
        term_write(transmission(string.format("a=t,f=100,i=%d,q=2", all_ids[i]), frames[i], "f"))
        _image_paths[all_ids[i]] = frames[i]
      end
      M.flush_batch()
      return last
    end

    local sent = send_batch(1)
    if sent < total then
      -- Detached: this is background feeding, and a child task would make the
      -- caller wait for the last frame before it could show the first.
      async
        .run(function()
          while sent < total do
            async.sleep(10)
            sent = send_batch(sent + 1)
          end
        end)
        :detach()
    end

    return all_ids, nil, frame_w, frame_h
  end

  -- Keyed on the source file: the frames are transmitted, not just produced, so
  -- a second run would send every frame to the terminal a second time.
  shared_work("frames:" .. path, function()
    -- Check frame cache first
    local frames = get_cached_frames(path, cache_dir)

    if not frames then
      -- Count frames first
      local count_result = async.system(build_frame_count_cmd(anim_tool, path), { text = true })
      local total_frames = 1
      if count_result.code == 0 and count_result.stdout then
        total_frames = tonumber(count_result.stdout:match "%d+") or 1
      end

      vim.fn.mkdir(cache_dir, "p")

      local cmd = build_frame_extract_cmd(anim_tool, path, cache_dir, total_frames)
      local result = async.system(cmd, { text = true, timeout = 30000 })
      if result.code ~= 0 then
        warn_extract_failed(anim_tool, result)
        vim.fn.delete(cache_dir, "rf")
        return nil
      end

      frames = vim.fn.glob(cache_dir .. "/frame_*.png", false, true)
      table.sort(frames)
      if #frames == 0 then
        vim.fn.delete(cache_dir, "rf")
        return nil
      end
    end

    return transmit_frames(frames)
  end, callback)
end

--- Display an image at a screen position.
--- For static images: uses a=p (lightweight, references previously transmitted data).
--- The terminal draws images over text, so the parts behind a float are left
--- out: the image goes out as the pieces that remain around it.
---@param image_id integer  Kitty image ID from transmit_image()
---@param win integer  window handle
---@param row integer  0-indexed row within window content
---@param col integer  0-indexed column within window content
---@param display_cols integer
---@param display_rows integer
---@param anim_path? string  if set, use a=T for animated GIF display
---@param img_w? integer  source image width in pixels (for cropping)
---@param img_h? integer  source image height in pixels (for cropping)
function M.put_image(image_id, win, row, col, display_cols, display_rows, anim_path, img_w, img_h)
  if not M.supports_kitty() then return end
  if not vim.api.nvim_win_is_valid(win) then return end

  local win_pos = vim.api.nvim_win_get_position(win)

  -- Check if the image is within visible window area.
  -- Use wininfo.height (documented to exclude the winbar) rather than
  -- nvim_win_get_height(), which still counts the winbar row.  Without
  -- this, the winbar offset added to `screen_row` further below is not
  -- mirrored in `visible_rows`, and the bottom-crop math lets images
  -- spill `winbar_height` rows into the statusline.
  local wininfo = vim.fn.getwininfo(win)[1]
  local win_height = wininfo.height
  local topline = wininfo.topline - 1 -- 0-indexed
  local leftcol = wininfo.leftcol or 0
  -- Gutter width (signcolumn + number + foldcolumn + statuscolumn). Buffer
  -- text starts at win_pos[2] + textoff, so Kitty placements need the same
  -- offset to line up with the centered placeholder text in the buffer.
  local textoff = wininfo.textoff or 0

  -- Image entirely above or below visible area
  local img_end_row = row + display_rows - 1
  if img_end_row < topline or row >= topline + win_height then return end

  -- Adjust screen position for scroll offset
  local visual_row = row - topline
  -- Compute border dimensions from window config
  local border_left_width = 0
  local border_top_height = 0
  local ok_cfg, win_cfg = pcall(vim.api.nvim_win_get_config, win)
  if ok_cfg and win_cfg.border then
    local border = win_cfg.border
    if type(border) == "table" then
      local left = border[8] -- 8th element = left border char
      if type(left) == "table" then left = left[1] end
      if left and left ~= "" then border_left_width = vim.api.nvim_strwidth(left) end
      local top = border[2] -- 2nd element = top border char
      if type(top) == "table" then top = top[1] end
      if top and top ~= "" then border_top_height = 1 end
    elseif border ~= "none" and border ~= "" then
      border_left_width = vim.api.nvim_strwidth "│"
      border_top_height = 1
    end
  end
  -- Adjust for horizontal scroll offset
  local visual_col = col - leftcol

  -- Image entirely to the left or right of visible area. The visible buffer
  -- column span is `win_width - textoff`, since the gutter consumes screen
  -- columns but not buffer columns.
  local visible_text_cols = vim.api.nvim_win_get_width(win) - textoff
  local img_end_col = col + display_cols - 1
  if img_end_col < leftcol or col >= leftcol + visible_text_cols then return end

  local screen_col = win_pos[2] + visual_col + border_left_width + textoff + 1

  -- Crop to visible area using source rectangle (no scaling distortion).
  -- Track x/y/w/h independently; emit them all together at the end so that
  -- terminals (notably WezTerm) that require a fully-specified source rect
  -- to honor any single dimension still get correct cropping.
  local src_x, src_y, src_w, src_h

  -- Left crop: image starts to the left of visible area
  if visual_col < 0 then
    local hidden_cols = -visual_col
    if img_w then
      src_x = math.floor(img_w * hidden_cols / display_cols)
      src_w = img_w - src_x
    end
    display_cols = display_cols - hidden_cols
    visual_col = 0
    screen_col = win_pos[2] + border_left_width + textoff + 1
  end

  -- Top crop: image starts above visible area
  if visual_row < 0 then
    local hidden_rows = -visual_row
    if img_h then
      src_y = math.floor(img_h * hidden_rows / display_rows)
      src_h = img_h - src_y
    end
    display_rows = display_rows - hidden_rows
    visual_row = 0
  end

  -- Account for the winbar (1 screen row above the buffer content).
  -- `wininfo.winrow` is the topmost screen row of the window frame, which
  -- includes the winbar when one is present. Without this offset, images
  -- are placed one row too high and overlap any wrapped header lines below
  -- the image label (most visible with long alt text).
  local winbar_height = 0
  local ok_wb, wb = pcall(function()
    return vim.wo[win].winbar
  end)
  if ok_wb and wb and wb ~= "" then winbar_height = 1 end
  local screen_row = wininfo.winrow + visual_row + border_top_height + winbar_height

  -- Bottom crop: image extends below visible area
  local visible_rows = win_height - visual_row
  if visible_rows <= 0 then return end
  if display_rows > visible_rows and img_h then
    local remaining_h = src_h or img_h
    src_h = math.floor(remaining_h * visible_rows / display_rows)
    display_rows = visible_rows
  end

  local visible_cols = visible_text_cols - visual_col
  if visible_cols <= 0 then return end
  if display_cols > visible_cols and img_w then
    local remaining_w = src_w or img_w
    src_w = math.floor(remaining_w * visible_cols / display_cols)
    display_cols = visible_cols
  end

  local whole = {
    top = screen_row,
    left = screen_col,
    bottom = screen_row + display_rows - 1,
    right = screen_col + display_cols - 1,
  }
  local pieces = cover.subtract(whole, cover.rects(win))
  if #pieces == 0 then return end
  local cut = #pieces > 1 or not vim.deep_equal(pieces[1], whole)
  -- A piece can only be cut out of an image whose size is known.
  if cut and not (img_w and img_h) then return end

  local img_path = anim_path or (is_ghostty() and _image_paths[image_id] or nil)
  if img_path and #pieces > 1 then
    -- Transmitting again (below) drops the placements made so far, so only
    -- one piece can be shown: the largest.
    table.sort(pieces, function(a, b)
      local function area(p)
        return (p.bottom - p.top + 1) * (p.right - p.left + 1)
      end
      return area(a) > area(b)
    end)
    pieces = { pieces[1] }
  end

  for _, piece in ipairs(pieces) do
    local cols, rows = piece.right - piece.left + 1, piece.bottom - piece.top + 1
    local x, y, w, h = src_x, src_y, src_w, src_h
    if cut then
      local base_x, base_y = src_x or 0, src_y or 0
      local base_w, base_h = src_w or img_w, src_h or img_h
      local from_col, from_row = piece.left - screen_col, piece.top - screen_row
      local dx, dy = math.floor(base_w * from_col / display_cols), math.floor(base_h * from_row / display_rows)
      x, y = base_x + dx, base_y + dy
      w = math.max(1, math.floor(base_w * (from_col + cols) / display_cols) - dx)
      h = math.max(1, math.floor(base_h * (from_row + rows) / display_rows) - dy)
    end

    -- Build crop params: if any of x/y/w/h is set, emit all four (with defaults
    -- for the unset dimensions). Some terminals interpret a partial source rect
    -- as "no crop" and silently scale the entire image into the display cells.
    local params = ""
    if (x or y or w or h) and img_w and img_h then
      params = string.format(",x=%d,y=%d,w=%d,h=%d", x or 0, y or 0, w or img_w, h or img_h)
    end
    -- Placements without an ID may replace one another, so pieces of one image
    -- are told apart by where they are.
    if #pieces > 1 then params = params .. string.format(",p=%d", piece.top * 10000 + piece.left) end

    local message
    if img_path then
      -- Transmit and display in one step (a=T).
      -- Used for animated GIFs and as a Ghostty workaround: Ghostty does not
      -- reliably place images with a=p after a=t, so we re-transmit each time.
      message =
        transmission(string.format("a=T,f=100,i=%d,c=%d,r=%d%s,C=1,q=2", image_id, cols, rows, params), img_path, "f")
    else
      -- Static: put a previously transmitted image
      message = string.format("\x1b_Ga=p,i=%d,c=%d,r=%d%s,C=1,q=2\x1b\\", image_id, cols, rows, params)
    end

    term_write "\x1b[s"
    move_cursor(piece.left, piece.top)
    term_write(message)
    term_write "\x1b[u"
  end
end

--- Delete all placements for an image but keep the transmitted data.
---@param image_id integer
function M.clear_placements(image_id)
  if not M.supports_kitty() then return end
  term_write(string.format("\x1b_Ga=d,d=a,i=%d,q=2\x1b\\", image_id))
end

--- Delete all images and placements from terminal memory.
function M.delete_all()
  if not M.supports_kitty() then return end
  term_write "\x1b_Ga=d,d=A,q=2\x1b\\"
  for id, path in pairs(_image_paths) do
    if _temp_image_paths[id] then os.remove(path) end
  end
  _image_paths = {}
  _temp_image_paths = {}
end

--- Delete a stored image from terminal memory
---@param image_id integer
function M.delete_image(image_id)
  if not M.supports_kitty() then return end
  term_write(string.format("\x1b_Ga=d,d=i,i=%d\x1b\\", image_id))
  if _temp_image_paths[image_id] and _image_paths[image_id] then
    os.remove(_image_paths[image_id])
    _temp_image_paths[image_id] = nil
  end
  _image_paths[image_id] = nil
end

--- Delete multiple images
---@param image_ids integer[]
function M.delete_images(image_ids)
  if not M.supports_kitty() or #image_ids == 0 then return end
  local parts = {}
  for _, id in ipairs(image_ids) do
    table.insert(parts, string.format("\x1b_Ga=d,d=i,i=%d\x1b\\", id))
    if _temp_image_paths[id] and _image_paths[id] then
      os.remove(_image_paths[id])
      _temp_image_paths[id] = nil
    end
    _image_paths[id] = nil
  end
  term_write(table.concat(parts))
end

--- Clear all images from terminal memory (once per Neovim session).
--- Removes stale image data from previous sessions that may interfere
--- with new transmissions using the same ID range.
function M.clear_all()
  if _session_cleared then return end
  _session_cleared = true
  if not M.supports_kitty() then return end
  -- d=A: delete all stored image data and placements
  term_write "\x1b_Ga=d,d=A\x1b\\"
  -- Reset ID counter and path mapping to ensure clean state
  _image_id = 100
  for id, path in pairs(_image_paths) do
    if _temp_image_paths[id] then os.remove(path) end
  end
  _image_paths = {}
  _temp_image_paths = {}

  -- Ensure images are cleaned up when Neovim exits (e.g. :restart in Kitty)
  vim.api.nvim_create_autocmd("VimLeavePre", {
    once = true,
    callback = function()
      M.delete_all()
    end,
  })
end

return M
