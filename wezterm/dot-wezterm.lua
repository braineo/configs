-- Pull in the wezterm API
local wezterm = require("wezterm")

-- This table will hold the configuration.
local config = {}

-- In newer versions of wezterm, use the config_builder which will
-- help provide clearer error messages
if wezterm.config_builder then
  config = wezterm.config_builder()
end

local is_mac = io.popen("uname -s", "r"):read("*l") == "Darwin"

local function get_split_pane_args(pane)
  local process = pane:get_foreground_process_info()
  local args = {}
  wezterm.log_info(process)
  if process then
    if process.name == "ssh" then
      args = process.argv
    -- only handle docker exec
    elseif process.name == "docker" then
      local is_exec = false
      for _, arg in ipairs(process.argv) do
        if arg == "exec" then
          is_exec = true
          break
        end
      end
      if is_exec then
        args = process.argv
      end
    end
  end
  return args
end

-- This is where you actually apply your config choices

config.audible_bell = "Disabled"
config.scrollback_lines = 1000000

-- For example, changing the color scheme:
config.color_scheme = "Snazzy"

local config_font = wezterm.font_with_fallback({
  { family = "JetBrains Mono" },
  { family = "Noto Color Emoji" },
  { family = "Symbols Nerd Font Mono" },

  { family = "LXGW Neo XiHei" },
  { family = "WenQuanYi Micro Hei" },
})

local config_font_size = is_mac and 12.0 or 8.0

config.font = config_font
config.font_size = config_font_size
config.command_palette_font_size = config_font_size

config.window_background_opacity = 0.95

-- Compact: no KDE title bar; window buttons live in a one-line tab bar
config.window_decorations = "INTEGRATED_BUTTONS|RESIZE"
-- The other style is one line of text high, with no space around it
config.use_fancy_tab_bar = true
config.show_close_tab_button_in_tabs = false
config.tab_max_width = 40

-- Mark the tabs of Claude sessions that wait for an answer or are done.  Claude
-- says how its sessions are doing, and their terminal which pane each is in.
local agent_marks = {
  waiting = { text = "● ", color = "#f3f99d" },
  done = { text = "✓ ", color = "#5af78e" },
}
-- Here and not in a local, to outlive a reload of this file
wezterm.GLOBAL.agents = wezterm.GLOBAL.agents or {}
wezterm.GLOBAL.agents_changes = wezterm.GLOBAL.agents_changes or 0

local function check_agents()
  -- An app started from the macOS Dock lacks these in its PATH
  local ok, out = wezterm.run_child_process({
    "sh",
    "-c",
    'PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin" exec claude agents --json',
  })
  if not ok then
    return
  end
  local by_pid, pids = {}, {}
  for _, session in ipairs(wezterm.json_parse(out)) do
    by_pid[tostring(session.pid)] = { status = session.status, name = session.name }
    table.insert(pids, tostring(session.pid))
  end
  local by_tty = {}
  if #pids > 0 then
    local _, ttys = wezterm.run_child_process({ "ps", "-o", "pid=,tty=", "-p", table.concat(pids, ",") })
    for pid, tty in ttys:gmatch("(%d+)%s+(%S+)") do
      by_tty["/dev/" .. tty] = by_pid[pid]
    end
  end

  local before, agents, changed = wezterm.GLOBAL.agents, {}, false
  for _, window in ipairs(wezterm.mux.all_windows()) do
    for _, tab in ipairs(window:tabs()) do
      for _, pane in ipairs(tab:panes()) do
        local id = tostring(pane:pane_id())
        local agent = by_tty[pane:get_tty_name() or ""]
        local was, name = before[id] and before[id].status, before[id] and before[id].name
        if agent and agent.status == "idle" and (was == "busy" or was == "done") then
          agent.status = "done"
        end
        changed = changed or was ~= (agent and agent.status) or name ~= (agent and agent.name)
        agents[id] = agent
      end
    end
  end
  wezterm.GLOBAL.agents = agents
  if changed then
    wezterm.GLOBAL.agents_changes = wezterm.GLOBAL.agents_changes + 1
  end
end

wezterm.on("update-status", function(window)
  -- This runs for every window, every second
  if os.time() - (wezterm.GLOBAL.agents_checked or 0) >= 2 then
    wezterm.GLOBAL.agents_checked = os.time()
    local ok, err = pcall(check_agents)
    if not ok then
      wezterm.log_error("Claude sessions: " .. tostring(err))
    end
  end
  -- What is done is over once seen
  if window:is_focused() then
    for _, pane in ipairs(window:active_tab():panes()) do
      local agent = wezterm.GLOBAL.agents[tostring(pane:pane_id())]
      if agent and agent.status == "done" then
        agent.status = "idle"
        wezterm.GLOBAL.agents_changes = wezterm.GLOBAL.agents_changes + 1
      end
    end
  end
  -- The tabs are drawn again only if something WezTerm knows of changes, like
  -- this status, in which both values show nothing
  window:set_right_status(wezterm.GLOBAL.agents_changes % 2 == 0 and "" or "\x1b[0m")
end)

-- Leave "user@host: " out of the title, and the start of a path that is too
-- long, as its end says more.  Claude's own title can be its version: show the
-- name of the session
wezterm.on("format-tab-title", function(tab, _, _, _, _, max_width)
  local title = tab.tab_title
  if not title or #title == 0 then
    local agent = wezterm.GLOBAL.agents[tostring(tab.active_pane.pane_id)]
    title = agent and agent.name or tab.active_pane.title:gsub("^[%w._-]+@[%w._-]+: ?", "")
  end
  local mark
  for _, pane in ipairs(tab.panes) do
    local agent = wezterm.GLOBAL.agents[tostring(pane.pane_id)]
    local status = agent and agent.status
    if status == "waiting" or (status == "done" and not mark) then
      mark = agent_marks[status]
    end
  end
  local prefix = " " .. (tab.tab_index + 1) .. ": "
  local room = max_width - #prefix - 1 - (mark and 2 or 0)
  if title:find("^[~/]") and wezterm.column_width(title) > room then
    title = "…" .. wezterm.truncate_left(title, room - 1)
  end
  if mark then
    return {
      { Text = prefix },
      { Foreground = { Color = mark.color } },
      { Text = mark.text .. title .. " " },
    }
  end
  return prefix .. title .. " "
end)

config.keys = {
  {
    key = "o",
    mods = "CTRL|SHIFT",
    action = wezterm.action.SplitVertical({ domain = "CurrentPaneDomain" }),
  },

  {
    key = "o",
    mods = "CTRL|SHIFT|ALT",
    action = wezterm.action_callback(function(window, pane)
      local something = get_split_pane_args(pane)
      window:perform_action(
        wezterm.action.SplitVertical({
          domain = "CurrentPaneDomain",
          args = get_split_pane_args(pane),
        }),
        pane
      )
    end),
  },

  {
    key = "e",
    mods = "CTRL|SHIFT",
    action = wezterm.action.SplitHorizontal({ domain = "CurrentPaneDomain" }),
  },

  {
    key = "e",
    mods = "CTRL|SHIFT|ALT",

    action = wezterm.action_callback(function(window, pane)
      local something = get_split_pane_args(pane)
      window:perform_action(
        wezterm.action.SplitHorizontal({
          domain = "CurrentPaneDomain",
          args = get_split_pane_args(pane),
        }),
        pane
      )
    end),
  },
}

config.window_frame = {
  font = config_font,
  font_size = config_font_size,
}

config.check_for_updates = false

config.enable_kitty_keyboard = true
-- and finally, return the configuration to wezterm
return config
