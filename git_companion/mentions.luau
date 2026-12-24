--!nonstrict
-- Mention notifications for the Mentions tab.
--
-- Only the forges whose notification APIs distinguish mentions are supported:
-- Gitea's notification threads carry no reason, so there is no tab there.
--   GitHub: GET /notifications (unread), keeping reasons `mention` (you are
--           @mentioned) and `team_mention` (a team you belong to is mentioned).
--           That second reason is what covers "my teams" without listing them.
--   GitLab: GET /todos (pending), keeping actions `mentioned` and
--           `directly_addressed`; a group mention creates a to-do for every
--           member, so it lands here too.
--
-- Both sources are notification state rather than open-item state: reading a
-- GitHub notification or marking a GitLab to-do done removes it next refresh.

local M = {}

local GITHUB_REASONS = { mention = true, team_mention = true }
local GITLAB_ACTIONS = { mentioned = true, directly_addressed = true }
-- GitLab work items cover issues, including newer projects where the to-do
-- target type may be WorkItem rather than Issue.
local GITLAB_TARGETS = { Issue = true, MergeRequest = true, WorkItem = true }

local GITHUB_ENDPOINT = "notifications?all=false&per_page=50"
local GITLAB_ENDPOINT = "todos?state=pending&per_page=100"

function M.enabled(platform)
  return (platform == "github" or platform == "gitlab")
    and noctalia.getConfig("show_mentions") ~= false
end

-- ── Scope ───────────────────────────────────────────────────

-- Same precedence as the rest of the service: group/owner first, then repo.
local function matchesGithubScope(fullName, scope)
  if scope.group ~= "" then
    local owner = fullName:match("^([^/]+)/") or fullName
    return owner:lower() == scope.group:lower()
  end
  if scope.repo ~= "" then
    return fullName:lower() == scope.repo:lower()
  end
  return true
end

local function matchesGitlabScope(path, scope)
  if scope.group ~= "" then
    local project, group = path:lower(), scope.group:lower()
    return project == group or project:sub(1, #group + 1) == group .. "/"
  end
  if scope.repo ~= "" then
    return path:lower() == scope.repo:lower()
  end
  return true
end

-- ── GitHub ──────────────────────────────────────────────────

-- subject.url is an API resource URL. repository.html_url gives the web base
-- of the same forge (including GitHub Enterprise), so only the trailing
-- resource path has to be translated from the API spelling to the web one.
local function githubTarget(node)
  local subject = node.subject or {}
  local repo = node.repository or {}
  local base = repo.html_url
  local path = tostring(subject.url or ""):match("/repos/[^/]+/[^/]+/(.+)$")
  if type(base) ~= "string" or base == "" or not path then return nil end

  local number = path:match("^pulls/(%d+)$")
  if number then return base .. "/pull/" .. number, "#" .. number end
  number = path:match("^issues/(%d+)$")
  if number then return base .. "/issues/" .. number, "#" .. number end
  number = path:match("^discussions/(%d+)$")
  if number then return base .. "/discussions/" .. number, "#" .. number end
  local sha = path:match("^commits/(%x+)$")
  if sha then return base .. "/commit/" .. sha, "@" .. sha:sub(1, 7) end
  return nil
end

local function normalizeGithub(raw, scope)
  if type(raw) ~= "table" or not GITHUB_REASONS[raw.reason] then return nil end
  local repo = raw.repository or {}
  local fullName = tostring(repo.full_name or "")
  if not matchesGithubScope(fullName, scope) then return nil end
  local url, suffix = githubTarget(raw)
  if not url then return nil end
  local subject = raw.subject or {}
  return {
    title = subject.title or "",
    url = url,
    ref = (fullName ~= "" and fullName or "?") .. (suffix or ""),
    targetBranch = "",
    mergeStatus = "",
  }
end

local function normalizeGithubList(decoded, scope)
  if type(decoded) ~= "table" then return nil end
  local list = {}
  for _, raw in ipairs(decoded) do
    local item = normalizeGithub(raw, scope)
    if item then table.insert(list, item) end
  end
  return list
end

-- ── GitLab ──────────────────────────────────────────────────

local function normalizeGitlab(raw, scope)
  if type(raw) ~= "table" or not GITLAB_ACTIONS[raw.action_name] then return nil end
  local targetType = raw.target_type or ""
  if not GITLAB_TARGETS[targetType] then return nil end
  local project = raw.project or {}
  local path = tostring(project.path_with_namespace or "")
  if not matchesGitlabScope(path, scope) then return nil end
  local target = raw.target or {}
  local url = raw.target_url
  if type(url) ~= "string" or url == "" then return nil end
  local prefix = targetType == "MergeRequest" and "!" or "#"
  local ref = path
  if target.iid ~= nil then ref = ref .. prefix .. tostring(target.iid) end
  return {
    title = target.title or raw.body or "",
    url = url,
    ref = ref,
    targetBranch = "",
    mergeStatus = "",
  }
end

-- Repeated mentions of the same issue/MR yield several to-dos but one row.
local function normalizeGitlabList(decoded, scope)
  if type(decoded) ~= "table" then return nil end
  local list, seen = {}, {}
  for _, raw in ipairs(decoded) do
    local item = normalizeGitlab(raw, scope)
    if item and not seen[item.url] then
      seen[item.url] = true
      table.insert(list, item)
    end
  end
  return list
end

-- ── Entry point ─────────────────────────────────────────────

-- done(items, errorLine): items in API order, each in the shared item shape
-- (mergeStatus empty: notification rows stay flat). An error leaves the
-- previous tab content in place in the service.
function M.fetch(platform, scope, done)
  if platform == "github" then
    noctalia.runAsync({"gh", "api", GITHUB_ENDPOINT}, function(res)
      if res.exitCode ~= 0 then return done(nil, res.stderr or "") end
      local decoded = noctalia.json.decode(res.stdout or "")
      local list = normalizeGithubList(decoded, scope)
      if not list then return done(nil, "gh returned an unexpected response") end
      done(list, nil)
    end)
    return
  end
  if platform == "gitlab" then
    noctalia.runAsync({"glab", "api", GITLAB_ENDPOINT}, function(res)
      if res.exitCode ~= 0 then return done(nil, res.stderr or "") end
      local decoded = noctalia.json.decode(res.stdout or "")
      local list = normalizeGitlabList(decoded, scope)
      if not list then return done(nil, "glab returned an unexpected response") end
      done(list, nil)
    end)
    return
  end
  done({}, nil)
end

return M
