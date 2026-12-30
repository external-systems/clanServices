-- One shape for every line (D297): the labels stay few, or Loki keeps an
-- index entry per login session and per container.
local levels = { ["0"] = "emerg", ["1"] = "alert", ["2"] = "crit", ["3"] = "error", ["4"] = "warn", ["5"] = "notice", ["6"] = "info", ["7"] = "debug" }

local file = io.open("/proc/sys/kernel/hostname")
local machine = file:read("*l")
file:close()

function journal(tag, time, record)
    local unit = record["_SYSTEMD_UNIT"] or record["SYSLOG_IDENTIFIER"] or record["_TRANSPORT"] or "unknown"
    unit = unit:gsub("^session%-%w+%.scope$", "session.scope"):gsub("@.*%.", "@."):gsub("^cri%-containerd%-.*", "cri-containerd.scope")
    local text = record["MESSAGE"]
    if type(text) ~= "string" then return -1, 0, 0 end
    return 2, 0, { machine = machine, unit = unit, level = levels[tostring(record["PRIORITY"])] or "info", program = record["SYSLOG_IDENTIFIER"] or unit, message = text }
end

function pods(tag, time, record)
    local namespace, pod, container = string.match(record["file"] or "", "/([^/_]+)_([^/_]+)_[^/]+/([^/]+)/[^/]+$")
    local text = record["log"]
    if not namespace or type(text) ~= "string" then return -1, 0, 0 end
    return 2, 0, { machine = machine, namespace = namespace, pod = pod, container = container, message = text }
end
