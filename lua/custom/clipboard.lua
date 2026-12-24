---@brief Portable clipboard provider.
---
--- Neovim's auto-detection only finds *installed* tools (xclip, wl-copy, pbcopy, win32yank, …).
--- On a machine without them (a WSL box without nix, a remote server, …) `clipboard=unnamedplus`
--- silently does nothing, because the built-in OSC 52 fallback is skipped whenever 'clipboard' is
--- set. This module picks a provider that works everywhere, in this order:
---
---  1. Inside herdr or an SSH session → copy with OSC 52. It only needs the terminal, so it
---     reaches the *client's* clipboard even when nvim runs on a remote machine.
---  2. WSL → clip.exe / powershell.exe (ship with Windows, independent of WSLg).
---  3. Anything Neovim detects by itself (pbcopy, wl-copy, xclip, win32yank, tmux, …) → untouched.
---  4. Nothing found → OSC 52.
---
--- Paste uses a local tool when available (never over SSH, where it would read the remote's
--- clipboard), otherwise an OSC 52 query. herdr 0.9 forwards OSC 52 *writes* but never answers
--- *queries*, so inside herdr the query is only a short-timeout last resort; when no local tool
--- exists there, use the terminal's paste (Ctrl+Shift+V) in insert mode instead.
local M = {}

local OSC52_PASTE_TIMEOUT = 500 -- ms; terminals that support OSC 52 queries answer within a few ms
local OSC52_MAX_BYTES = 100 * 1024 -- above this many terminals reject the sequence; prefer a local tool

local function exe(cmd) return vim.fn.executable(cmd) == 1 end

local function is_mac() return vim.uv.os_uname().sysname == 'Darwin' end

local function in_ssh()
  local env = vim.env
  return env.SSH_TTY ~= nil or env.SSH_CONNECTION ~= nil or env.SSH_CLIENT ~= nil
end

local function in_wsl()
  if vim.env.WSL_DISTRO_NAME or vim.env.WSL_INTEROP then return true end
  local f = io.open('/proc/sys/kernel/osrelease', 'r')
  if not f then return false end
  local release = f:read '*a' or ''
  f:close()
  return release:lower():find('microsoft', 1, true) ~= nil
end

local function in_herdr() return vim.env.TERM_PROGRAM == 'herdr' end

--- Would Neovim's own auto-detection pick a tool? Mirrors `provider#clipboard#Executable()`.
local function nvim_detects_tool()
  local env = vim.env
  if is_mac() and exe 'pbcopy' then return true end
  if env.WAYLAND_DISPLAY and exe 'wl-copy' and exe 'wl-paste' then return true end
  if env.WAYLAND_DISPLAY and exe 'waycopy' and exe 'waypaste' then return true end
  if env.DISPLAY and (exe 'xsel' or exe 'xclip') then return true end
  if exe 'lemonade' or exe 'doitclient' or exe 'win32yank.exe' or exe 'termux-clipboard-set' then return true end
  if exe 'putclip' and exe 'getclip' then return true end
  if exe 'clip' and exe 'powershell' then return true end
  if env.TMUX and exe 'tmux' then return true end
  return false
end

local POWERSHELL_PASTE = {
  'powershell.exe',
  '-NoLogo',
  '-NoProfile',
  '-NonInteractive',
  '-c',
  '[Console]::Out.Write($(Get-Clipboard -Raw).tostring().replace("`r", ""))',
}

--- Local paste command, most reliable first. nil when nothing is available.
local function local_paste_cmd()
  if exe 'powershell.exe' then -- WSL and native Windows
    return POWERSHELL_PASTE
  elseif is_mac() and exe 'pbpaste' then
    return { 'pbpaste' }
  elseif vim.env.WAYLAND_DISPLAY and exe 'wl-paste' then
    return { 'wl-paste', '--no-newline' }
  elseif vim.env.DISPLAY and exe 'xclip' then
    return { 'xclip', '-o', '-selection', 'clipboard' }
  elseif vim.env.DISPLAY and exe 'xsel' then
    return { 'xsel', '-o', '-b' }
  elseif vim.env.TMUX and exe 'tmux' then
    return { 'sh', '-c', 'tmux refresh-client -l && sleep 0.05 && tmux save-buffer -' }
  end
  return nil
end

--- Copy command used only for yanks too large for OSC 52; must exit on its own (no daemon).
local function overflow_copy_cmd()
  if in_wsl() and exe 'clip.exe' then
    return { 'clip.exe' }
  elseif is_mac() and exe 'pbcopy' then
    return { 'pbcopy' }
  end
  return nil
end

--- OSC 52 copy, optionally spilling over to `fallback` for very large yanks.
local function osc52_copy(osc52, reg, fallback)
  local osc = osc52.copy(reg)
  return function(lines)
    local text = table.concat(lines, '\n')
    if fallback and #text > OSC52_MAX_BYTES then
      vim.fn.system(fallback, text)
      return
    end
    osc(lines)
  end
end

--- Like `vim.ui.clipboard.osc52.paste()`, but gives up quickly instead of blocking for 10 s when
--- the terminal never answers.
local function osc52_paste(reg)
  local selection = reg == '+' and 'c' or 'p'
  return function()
    local contents ---@type string?
    local id = vim.api.nvim_create_autocmd('TermResponse', {
      callback = function(ev)
        local encoded = ev.data.sequence:match '\027%]52;%w?;([A-Za-z0-9+/=]*)'
        if encoded then
          contents = vim.base64.decode(encoded)
          return true
        end
      end,
    })
    vim.api.nvim_ui_send(string.format('\027]52;%s;?\027\\', selection))
    local ok = vim.wait(OSC52_PASTE_TIMEOUT, function() return contents ~= nil end)
    pcall(vim.api.nvim_del_autocmd, id)
    if not ok or contents == nil then return 0 end
    return vim.split(contents, '\n')
  end
end

local function osc52_provider(osc52, name, paste, fallback)
  return {
    name = name,
    copy = { ['+'] = osc52_copy(osc52, '+', fallback), ['*'] = osc52_copy(osc52, '*', fallback) },
    paste = { ['+'] = paste or osc52_paste '+', ['*'] = paste or osc52_paste '*' },
    cache_enabled = 0,
  }
end

--- Must run before the clipboard provider initialises (before anything calls `has('clipboard')`).
function M.setup()
  local ok, osc52 = pcall(require, 'vim.ui.clipboard.osc52')
  if not ok then
    return -- Neovim < 0.10: leave Neovim's own detection alone
  end

  if in_herdr() or in_ssh() then
    local remote = in_ssh()
    vim.g.clipboard =
      osc52_provider(osc52, remote and 'osc52-ssh' or 'osc52-herdr', not remote and local_paste_cmd() or nil, not remote and overflow_copy_cmd() or nil)
    return
  end

  if in_wsl() and exe 'clip.exe' then
    local paste = local_paste_cmd() -- powershell.exe when present
    vim.g.clipboard = {
      name = 'wsl-clip',
      copy = { ['+'] = 'clip.exe', ['*'] = 'clip.exe' },
      paste = { ['+'] = paste or osc52_paste '+', ['*'] = paste or osc52_paste '*' },
      cache_enabled = 0,
    }
    return
  end

  if nvim_detects_tool() then
    return -- Neovim's built-in detection is enough
  end

  vim.g.clipboard = osc52_provider(osc52, 'osc52', nil, nil)
end

return M
