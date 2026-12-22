local projects = require("projects")
local mac = glab.os == "macos"

local function emacs(form)
  local ok, _, err = glab.run({ "emacsclient", "-n", "--eval",
    "(progn (select-frame-set-input-focus (selected-frame)) " .. form .. ")" })
  if not ok then
    error(err)
  end
end

glab.opener("magit", function(item)
  emacs(("(magit-status %q)"):format(projects.checkout(item)))
end)

glab.opener("claude in emacs", function(item)
  emacs(("(let ((default-directory %q)) (claude-code-ide))"):format(projects.checkout(item) .. "/"))
end)

glab.opener("claude in ghostty", function(item)
  local dir = "--working-directory=" .. projects.checkout(item)
  glab.spawn(mac and { "open", "-na", "Ghostty", "--args", dir, "-e", "claude" }
    or { "ghostty", dir, "-e", "claude" })
end)

glab.opener("claude desktop", function(item)
  glab.spawn({ mac and "open" or "xdg-open",
    "claude://code/new?folder=" .. projects.urlencode(projects.checkout(item)) })
end)

return {
  gitlab_url = "<URL>",
  token = "<TOKEN>",
  me = "<NAME>",
  refresh_interval_secs = 60,
  teams = {
  },
  kanban_columns = {
    { name = "Open", statuses = { "", "Draft", "To Do", "Backlog" } },
    { name = "In Progress", statuses = { "In Progress" } },
    { name = "Awaits Review", statuses = { "Awaits Review" } },
    { name = "Closed", statuses = { "Done", "Won't Do", "Duplicate" } },
    { name = "Blocked", statuses = { "Blocked" } },
  },
  filters = {
    {
      name = "My open issues",
      kind = "issue",
      conditions = {
        { field = "assignee", op = "eq", value = "$me" },
        { field = "state", op = "eq", value = "opened" },
      },
    },
    { name = "Unassigned issues", kind = "issue", conditions = { { field = "assignee", op = "eq", value = "none" } } },
    {
      name = "My open MRs",
      kind = "merge_request",
      conditions = { { field = "author", op = "eq", value = "$me" }, { field = "state", op = "eq", value = "opened" } },
    },
    {
      name = "Needs my review",
      kind = "merge_request",
      conditions = {
        { field = "state", op = "eq", value = "opened" },
        { field = "reviewer", op = "contains", value = "$me" },
        { field = "draft", op = "eq", value = "false" },
        { field = "approved_by", op = "not_contains", value = "$me" },
      },
    },
    {
      name = "Ready to merge",
      kind = "merge_request",
      conditions = { { field = "merge_status", op = "eq", value = "mergeable" } },
    },
  },
  hide_comment = function(note)
    local first = note.body:match("^%S+")
    return ("-" .. note.author .. "-"):match("%-bot%-") ~= nil or (first ~= nil and first:match("^/%a[%w_-]*$") ~= nil)
  end,
}
