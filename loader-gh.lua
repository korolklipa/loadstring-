-- Edit FIXED_BASE_URL when your server URL changes; the loadstring below never changes.
-- Host this file on a static URL (e.g. raw GitHub) and load it with game:HttpGet.
--[[
    Roblox KeyAuth loader
    ---------------------
    Served by GET /loader with the server URL injected automatically.
    Load it once with:
        loadstring(game:HttpGet("https://YOURDOMAIN/loader"))()

    Flow: read cached key -> POST /activate (binds HWID on first use) ->
    GET /script with the returned HMAC token -> loadstring + run.

    Works with executors providing gethwid(), request/http_request/syn.request
    (or HttpService:RequestAsync), and readfile/writefile. Missing pieces are
    detected at runtime; this is intentionally dependency-free (no require).
]]

local FIXED_BASE_URL = "https://subsection-substances-unit-closes.trycloudflare.com"

local CONFIG = {
    BASE_URL = "__BASE_URL__",
    FOLDER = "KeyAuth",
    KEY_FILE = "key.txt",
    HWID_FILE = "hwid.txt",
    LOADER_VERSION = "1.3.4-gh",
    NETWORK_TIMEOUT = 12,
    DOWNLOAD_TIMEOUT = 90,
    FETCH_ATTEMPTS = 2,
    RETRY_DELAY = 0.8,
    CHUNK_SIZE = 65536,
    CHUNK_ATTEMPTS = 4,
    CHUNK_BACKOFF = 0.2,
}

local genv = (type(getgenv) == "function" and getgenv()) or _G
local overrideBase = genv and genv.KeyAuth_BaseUrl
local overrideKey = genv and genv.KeyAuth_Key
local EXECUTOR_NAME = ""
pcall(function()
    local identify = identifyexecutor or getexecutorname
    if type(identify) == "function" then
        local ok, name = pcall(identify)
        if ok and name ~= nil then EXECUTOR_NAME = tostring(name) end
    end
end)
local IS_SOLARA = EXECUTOR_NAME:lower():find("solara", 1, true) ~= nil
local PLACEHOLDER = "__BASE" .. "_URL__"
local ACTIVE_BASE
local activateKey
local downloadAndRun

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function log(message)
    pcall(function() warn("[KeyAuth] " .. tostring(message)) end)
end

local DEBUG = genv and genv.KeyAuth_Debug == true

local function debugLog(message)
    if not DEBUG then return end
    pcall(function() print("[AutoHub] " .. tostring(message)) end)
end

local function firstLine(message)
    local text = tostring(message or "")
    return text:match("^[^\r\n]*") or text
end

local waitFn = (task and task.wait) or wait or function() end

local MESSAGES = {
    invalid_key = "Invalid license key. Check your key and try again.",
    key_revoked = "Your license has been revoked by the owner.",
    revoked = "Your license has been revoked by the owner.",
    key_expired = "Your license key has expired.",
    expired = "Your license key has expired.",
    hwid_mismatch = "This key is locked to another computer. Ask the owner to reset your HWID.",
    not_activated = "This key has not been activated yet. Run the loader again.",
    rate_limited = "Too many attempts. Please wait a minute and try again.",
    script_unavailable = "No script is available yet. Ask the owner to upload one.",
    bind_conflict = "The key was claimed by another PC just now. Try again.",
    invalid_token = "Your session expired. Please run the loader again.",
    server_error = "The license server returned an error. Try again later.",
    network = "Could not reach the license server. Check your connection and try again.",
    http_blocked = "Your executor blocked HTTP requests. Allow HTTP access in the executor settings or try another executor.",
    header_blocked = "Your executor blocked a request header. Update the executor or try another one.",
}

local function messageFor(status, fallback)
    if type(fallback) == "string" and fallback ~= "" then return fallback end
    return MESSAGES[status] or MESSAGES.server_error
end

-- ---------------------------------------------------------------------------
-- Local files (key cache / HWID fallback id)
-- ---------------------------------------------------------------------------
local function dataPath(name)
    return CONFIG.FOLDER .. "/" .. name
end

local function ensureFolder()
    if type(isfolder) == "function" then
        local ok, exists = pcall(isfolder, CONFIG.FOLDER)
        if ok and exists == true then return true end
    end
    if type(makefolder) == "function" then
        local ok = pcall(makefolder, CONFIG.FOLDER)
        if ok then return true end
    end
    return false
end

local function fileExists(path)
    if type(isfile) == "function" then
        local ok, exists = pcall(isfile, path)
        if ok then return exists == true end
    end
    if type(readfile) == "function" then
        local ok = pcall(readfile, path)
        return ok
    end
    return false
end

local function readFile(path)
    if type(readfile) ~= "function" then return nil end
    local ok, data = pcall(readfile, path)
    if ok and type(data) == "string" then return data end
    return nil
end

local function writeFile(path, data)
    if type(writefile) ~= "function" then return false end
    local ok = pcall(writefile, path, data)
    return ok == true
end

local function deleteFile(path)
    if type(delfile) == "function" then
        pcall(delfile, path)
    elseif type(writefile) == "function" then
        pcall(writefile, path, "")
    end
end

local function loadCachedKey()
    local path = dataPath(CONFIG.KEY_FILE)
    if not fileExists(path) then return "" end
    local raw = readFile(path)
    return raw and trim(raw) or ""
end

local function saveCachedKey(key)
    ensureFolder()
    if not writeFile(dataPath(CONFIG.KEY_FILE), key) then
        log("Warning: could not cache the key (readfile/writefile unavailable).")
    end
end

-- ---------------------------------------------------------------------------
-- HWID
-- ---------------------------------------------------------------------------
local function hashString(input)
    local h = 5381
    input = tostring(input)
    for i = 1, #input do
        h = (h * 33 + string.byte(input, i)) % 2147483647
    end
    return string.format("%08x", h)
end

local function username()
    local players = game and game.GetService and game:GetService("Players")
    if players and players.LocalPlayer then
        local ok, name = pcall(function() return players.LocalPlayer.Name end)
        if ok and type(name) == "string" and name ~= "" then return name end
    end
    if genv and type(genv.USER) == "string" then return genv.USER end
    return "unknown"
end

local function executorHwid()
    local getters = {
        function() return gethwid and gethwid() end,
        function() return get_hwid and get_hwid() end,
        function() return getHWID and getHWID() end,
        function() return syn and syn.get_hwid and syn.get_hwid() end,
        function() return http and http.get_hwid and http.get_hwid() end,
    }
    for _, getter in ipairs(getters) do
        local ok, value = pcall(getter)
        if ok and type(value) == "string" and #value > 0 then
            return value
        end
        if ok and type(value) == "number" then
            return tostring(value)
        end
    end
    return nil
end

local function persistentId()
    ensureFolder()
    local saved = readFile(dataPath(CONFIG.HWID_FILE))
    if saved and #trim(saved) >= 8 then return trim(saved) end
    local seed = table.concat({
        tostring(os and os.time and os.time() or 0),
        tostring(math.random and math.random(1, 2147483646) or 0),
        tostring({}),
        tostring(tick and tick() or 0),
    }, "|")
    local id = "gen-" .. hashString(seed) .. hashString(seed .. "|salt")
    writeFile(dataPath(CONFIG.HWID_FILE), id)
    return id
end

local function getHwid()
    local native = executorHwid()
    if native then
        return "hw-" .. hashString(native)
    end
    local home
    local ok, value = pcall(function() return HomeDirectory end)
    if ok and type(value) == "string" and #value > 0 then
        home = value
    elseif type(getenv) == "function" then
        local ok2, env = pcall(function() return getenv("LOCALAPPDATA") or getenv("HOME") end)
        if ok2 and type(env) == "string" and #env > 0 then home = env end
    end
    if home then
        return "fb-" .. hashString(home .. "|" .. username())
    end
    return "gen-" .. persistentId()
end

-- ---------------------------------------------------------------------------
-- HTTP + JSON (executor-agnostic)
-- ---------------------------------------------------------------------------
local function getService(name)
    if game and game.GetService then
        local ok, service = pcall(function() return game:GetService(name) end)
        if ok then return service end
    end
    return nil
end

local function jsonQuote(value)
    local escapes = {
        ['"'] = '\\"',
        ["\\"] = "\\\\",
        ["\b"] = "\\b",
        ["\f"] = "\\f",
        ["\n"] = "\\n",
        ["\r"] = "\\r",
        ["\t"] = "\\t",
    }
    local encoded = tostring(value):gsub('[%c\\"]', function(char)
        return escapes[char] or string.format("\\u%04x", string.byte(char))
    end)
    return '"' .. encoded .. '"'
end

local function encodeJson(tbl)
    local parts = {}
    for key, value in pairs(tbl) do
        if type(value) == "string" then
            parts[#parts + 1] = jsonQuote(key) .. ":" .. jsonQuote(value)
        elseif type(value) == "number" or type(value) == "boolean" then
            parts[#parts + 1] = jsonQuote(key) .. ":" .. tostring(value)
        end
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

local function decodeJsonFallback(text)
    local pos = 1
    local length = #text
    local parseValue

    local function peek()
        return text:sub(pos, pos)
    end

    local function skip()
        while pos <= length do
            local c = text:sub(pos, pos)
            if c == " " or c == "\n" or c == "\r" or c == "\t" then
                pos = pos + 1
            else
                break
            end
        end
    end

    local function parseString()
        pos = pos + 1
        local out = {}
        while pos <= length do
            local c = text:sub(pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(out)
            end
            if c == "\\" then
                local esc = text:sub(pos + 1, pos + 1)
                if esc == "u" then
                    local code = tonumber(text:sub(pos + 2, pos + 5), 16) or 63
                    if code < 128 then
                        out[#out + 1] = string.char(code)
                    elseif code < 2048 then
                        out[#out + 1] = string.char(
                            192 + math.floor(code / 64), 128 + code % 64)
                    else
                        out[#out + 1] = string.char(
                            224 + math.floor(code / 4096),
                            128 + math.floor(code / 64) % 64,
                            128 + code % 64)
                    end
                    pos = pos + 6
                elseif esc == "n" then
                    out[#out + 1] = "\n"; pos = pos + 2
                elseif esc == "r" then
                    out[#out + 1] = "\r"; pos = pos + 2
                elseif esc == "t" then
                    out[#out + 1] = "\t"; pos = pos + 2
                elseif esc == "b" then
                    out[#out + 1] = "\b"; pos = pos + 2
                elseif esc == "f" then
                    out[#out + 1] = "\f"; pos = pos + 2
                else
                    out[#out + 1] = esc; pos = pos + 2
                end
            else
                out[#out + 1] = c
                pos = pos + 1
            end
        end
        error("unterminated string")
    end

    local function parseNumber()
        local start = pos
        if peek() == "-" then pos = pos + 1 end
        while peek():match("%d") do pos = pos + 1 end
        if peek() == "." then
            pos = pos + 1
            while peek():match("%d") do pos = pos + 1 end
        end
        local e = peek()
        if e == "e" or e == "E" then
            pos = pos + 1
            local sign = peek()
            if sign == "+" or sign == "-" then pos = pos + 1 end
            while peek():match("%d") do pos = pos + 1 end
        end
        local value = tonumber(text:sub(start, pos - 1))
        if value == nil then error("bad number") end
        return value
    end

    local function parseArray()
        pos = pos + 1
        local arr = {}
        skip()
        if peek() == "]" then pos = pos + 1; return arr end
        while true do
            arr[#arr + 1] = parseValue()
            skip()
            local c = peek()
            if c == "," then
                pos = pos + 1
            elseif c == "]" then
                pos = pos + 1
                return arr
            else
                error("bad array")
            end
        end
    end

    local function parseObject()
        pos = pos + 1
        local obj = {}
        skip()
        if peek() == "}" then pos = pos + 1; return obj end
        while true do
            skip()
            if peek() ~= '"' then error("bad object key") end
            local key = parseString()
            skip()
            if peek() ~= ":" then error("missing colon") end
            pos = pos + 1
            obj[key] = parseValue()
            skip()
            local c = peek()
            if c == "," then
                pos = pos + 1
            elseif c == "}" then
                pos = pos + 1
                return obj
            else
                error("bad object")
            end
        end
    end

    parseValue = function()
        skip()
        local c = peek()
        if c == "{" then return parseObject() end
        if c == "[" then return parseArray() end
        if c == '"' then return parseString() end
        if text:sub(pos, pos + 3) == "true" then pos = pos + 4; return true end
        if text:sub(pos, pos + 4) == "false" then pos = pos + 5; return false end
        if text:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil end
        return parseNumber()
    end

    local value = parseValue()
    skip()
    if pos <= length then error("trailing data") end
    return value
end

local function decodeJson(text)
    local ok, decoded = pcall(function()
        return game:GetService("HttpService"):JSONDecode(text)
    end)
    if ok and type(decoded) == "table" then return decoded end
    local ok2, fallback = pcall(decodeJsonFallback, text)
    if ok2 and type(fallback) == "table" then return fallback end
    return nil
end

local function normalizeResponse(response)
    if type(response) ~= "table" then return nil end
    local code = response.StatusCode or response.status or response.status_code or response.code
    if not code and response.Success == true then code = 200 end
    code = tonumber(code)
    if not code or code < 100 then return nil end
    local body = response.Body or response.body or response.Data or response.data or ""
    if type(body) ~= "string" then body = tostring(body) end
    local headers = response.Headers or response.headers
    if type(headers) ~= "table" then headers = nil end
    return code, body, headers
end

local function isBlockedError(message)
    local text = tostring(message or ""):lower()
    return text:find("malicious", 1, true) ~= nil
        or text:find("blocked", 1, true) ~= nil
        or text:find("not allowed", 1, true) ~= nil
        or text:find("not permitted", 1, true) ~= nil
        or text:find("forbidden", 1, true) ~= nil
end

local function isHeaderError(message)
    local text = tostring(message or ""):lower()
    return text:find("header", 1, true) ~= nil
        or text:find("user agent", 1, true) ~= nil
        or text:find("user-agent", 1, true) ~= nil
        or text:find("useragent", 1, true) ~= nil
end

local function isOptionError(message)
    local text = tostring(message or ""):lower()
    return text:find("unknown", 1, true) ~= nil
        or text:find("unsupported", 1, true) ~= nil
        or text:find("invalid option", 1, true) ~= nil
        or text:find("unexpected option", 1, true) ~= nil
        or text:find("unexpected field", 1, true) ~= nil
end

-- Solara refuses to read a response body that arrives without Content-Length
-- (chunked, or re-chunked/compressed at a CDN edge) and raises "streaming
-- enabled is false". Opting into Streaming lets it buffer that body. The flag
-- is sent on every GET; providers that do not know the key are retried once
-- without it so other executors keep their previous behavior.
local function withStreaming(options)
    local copy = {}
    for key, value in pairs(options) do copy[key] = value end
    copy.Streaming = true
    return copy
end

local function headerNames(headers)
    local names = {}
    for key in pairs(headers or {}) do
        names[#names + 1] = tostring(key)
    end
    table.sort(names)
    if #names == 0 then return "none" end
    return table.concat(names, ",")
end

local PROVIDER_NAMES = {
    "request",
    "http_request",
    "syn.request",
    "http.request",
    "fluxus.request",
    "HttpService:RequestAsync",
}

-- Providers are built lazily and probed inside pcall: some executors raise
-- merely when a blocked function is read (Opiumware does this for
-- HttpService:RequestAsync), so nothing outside the request being made may
-- touch it.
local function requestProviders()
    local providers = {}
    providers[#providers + 1] = function()
        if type(request) ~= "function" then return nil end
        return function(options) return request(options) end
    end
    providers[#providers + 1] = function()
        if type(http_request) ~= "function" then return nil end
        return function(options) return http_request(options) end
    end
    -- Solara only documents request/http_request; skip the aliases and
    -- RequestAsync so a blocked function is never even read.
    if not IS_SOLARA then
        providers[#providers + 1] = function()
            if type(syn) ~= "table" or type(syn.request) ~= "function" then return nil end
            return function(options) return syn.request(options) end
        end
        providers[#providers + 1] = function()
            if type(http) ~= "table" or type(http.request) ~= "function" then return nil end
            return function(options) return http.request(options) end
        end
        providers[#providers + 1] = function()
            if type(fluxus) ~= "table" or type(fluxus.request) ~= "function" then return nil end
            return function(options) return fluxus.request(options) end
        end
        -- Last resort only. Never place this before the request-family functions:
        -- Opiumware rejects RequestAsync as a "malicious function" (even on access).
        providers[#providers + 1] = function()
            local service = getService("HttpService")
            if not service then return nil end
            local method = service.RequestAsync
            if type(method) ~= "function" then return nil end
            return function(options)
                return service:RequestAsync({
                    Url = options.Url,
                    Method = options.Method,
                    Body = options.Body,
                    Headers = options.Headers,
                })
            end
        end
    end
    return providers
end

local function urlEncode(value)
    return (tostring(value or ""):gsub("[^%w%-%._~]", function(char)
        return string.format("%%%02X", string.byte(char))
    end))
end

local function httpRequest(method, path, body, extraHeaders, skipRequestAsync, streaming)
    local url = ACTIVE_BASE .. path
    local headers = {}
    if body then headers["Content-Type"] = "application/json" end
    for key, value in pairs(extraHeaders or {}) do headers[key] = value end
    local safePath = path:gsub("%?.*$", "")

    local options = { Url = url, Method = method, Body = body, Headers = headers }
    local transportError
    local blocked = false
    local headerBlocked = false
    local tried = 0
    local providers = requestProviders()
    for index, factory in ipairs(providers) do
        local skip = skipRequestAsync and index == #providers
        if not skip then
            local name = PROVIDER_NAMES[index] or ("provider" .. tostring(index))
            local okFactory, sender = pcall(factory)
            if okFactory and type(sender) == "function" then
                tried = tried + 1
                local useStreaming = streaming
                debugLog(method .. " " .. safePath .. " via " .. name
                    .. " (headers: " .. headerNames(headers)
                    .. (useStreaming and ", streaming" or "") .. ")")
                local ok, response = pcall(sender, useStreaming and withStreaming(options) or options)
                if not ok and useStreaming and isOptionError(tostring(response)) then
                    -- Older builds that do not know the key: repeat the
                    -- request without it instead of failing the provider.
                    debugLog(name .. " rejected Streaming, retrying without it")
                    ok, response = pcall(sender, options)
                end
                if ok then
                    local code, text, responseHeaders = normalizeResponse(response)
                    if code then
                        debugLog(method .. " " .. safePath .. " -> HTTP " .. tostring(code))
                        return code, text, nil, false, tried, false, responseHeaders
                    end
                    transportError = "HTTP function returned an unexpected response."
                else
                    transportError = tostring(response)
                    if isHeaderError(transportError) then
                        headerBlocked = true
                        blocked = true
                        debugLog(name .. " rejected headers: " .. firstLine(transportError))
                        break
                    end
                    if isBlockedError(transportError) then blocked = true end
                end
            elseif not okFactory then
                transportError = tostring(sender)
                if isHeaderError(transportError) then
                    headerBlocked = true
                    blocked = true
                    break
                end
                if isBlockedError(transportError) then blocked = true end
            end
        end
    end
    if not transportError then
        transportError = "No supported HTTP function found in this executor."
    end
    return nil, nil, transportError, blocked, tried, headerBlocked
end

-- game:HttpGet/HttpGetAsync needs no request() table and works in executors
-- that block the POST-style APIs. It only returns a body, so use it after the
-- request providers, and only for GET endpoints.
local function gameHttpGet(url)
    if game == nil then
        return nil, nil, "game API unavailable", false
    end
    local transportError
    local blocked = false
    for _, name in ipairs({ "HttpGet", "HttpGetAsync" }) do
        local okFn, fn = pcall(function() return game[name] end)
        if okFn and type(fn) == "function" then
            local ok, text = pcall(fn, game, url)
            if ok and type(text) == "string" then
                return 200, text
            end
            if not ok then
                transportError = tostring(text)
                if isBlockedError(transportError) then blocked = true end
            end
        elseif not okFn then
            transportError = tostring(fn)
            if isBlockedError(transportError) then blocked = true end
        end
    end
    if not transportError then
        transportError = "game:HttpGet is unavailable in this executor."
    end
    return nil, nil, transportError, blocked
end

local function httpGet(path, headers)
    local code, body, err, blocked, tried, headerBlocked = httpRequest(
        "GET", path, nil, headers, true, true
    )
    if code then return code, body end
    local getCode, getBody, getErr, getBlocked = gameHttpGet(ACTIVE_BASE .. path)
    if getCode then return getCode, getBody end
    if not headerBlocked then
        local lateCode, lateBody, lateErr, lateBlocked, lateTried, lateHeaderBlocked = httpRequest(
            "GET", path, nil, headers, false, true
        )
        if lateCode then return lateCode, lateBody end
        return nil, nil, lateErr or getErr or err, blocked or getBlocked or lateBlocked,
            lateHeaderBlocked
    end
    return nil, nil, getErr or err, blocked or getBlocked, true
end

local function responseHeader(headers, name)
    if type(headers) ~= "table" then return nil end
    local wanted = name:lower()
    for key, value in pairs(headers) do
        if tostring(key):lower() == wanted then return tostring(value) end
    end
    return nil
end

local function chunkPath(basePath, offset)
    local separator = basePath:find("?", 1, true) and "&" or "?"
    return basePath .. separator .. "offset=" .. tostring(offset)
        .. "&limit=" .. tostring(CONFIG.CHUNK_SIZE)
end

-- One chunk with up to CHUNK_ATTEMPTS tries. Only transport failures are
-- retried: an HTTP answer (401, 503, ...) is returned for the usual error
-- handling instead of hammering the server.
local function requestChunk(basePath, headers, offset)
    local attempts = 0
    local code, body, err, blocked, headerBlocked, responseHeaders
    repeat
        attempts = attempts + 1
        code, body, err, blocked, _, headerBlocked, responseHeaders = httpRequest(
            "GET", chunkPath(basePath, offset), nil, headers, true, true
        )
        if code == 200 then
            return code, body, nil, false, false, attempts, responseHeaders
        end
        if code or headerBlocked then break end
        if attempts < CONFIG.CHUNK_ATTEMPTS then
            pcall(waitFn, CONFIG.CHUNK_BACKOFF)
        end
    until attempts >= CONFIG.CHUNK_ATTEMPTS
    return code, body, err, blocked, headerBlocked, attempts, responseHeaders
end

-- Sequential ranged download. Returns (200, assembled) on success, a server
-- status/body when the server answers with an error, or nil plus flags; the
-- last return is true when the server does not support ranges at all.
local function fetchScriptChunks(basePath, headers)
    local offset = 0
    local total
    local parts = {}
    local chunkIndex = 1
    while true do
        local code, body, err, blocked, headerBlocked, attempts, responseHeaders =
            requestChunk(basePath, headers, offset)
        if code ~= 200 then
            return code, body, err, blocked, headerBlocked, chunkIndex, attempts
        end
        if total == nil then
            total = tonumber(responseHeader(responseHeaders, "X-Total-Length"))
            if not total then
                return nil, nil, nil, false, false, nil, nil, true
            end
        end
        if #body == 0 then
            return nil, nil, "empty chunk", false, false, chunkIndex, attempts
        end
        parts[#parts + 1] = body
        offset = offset + #body
        if offset >= total then break end
        chunkIndex = chunkIndex + 1
    end
    local assembled = table.concat(parts)
    if #assembled ~= total then
        return nil, nil, "script size mismatch (expected " .. tostring(total)
            .. ", got " .. tostring(#assembled) .. ")", false, false, chunkIndex, nil
    end
    debugLog("script assembled from " .. tostring(#parts) .. " chunks ("
        .. tostring(#assembled) .. " bytes)")
    return 200, assembled
end

-- Old servers ignore offset/limit and send the whole body, so keep the
-- single-request ladder for them (and as the final fallback).
local function fetchScriptSingle(token)
    local headers = {
        ["Authorization"] = "Bearer " .. token,
    }
    local queryPath = "/script?token=" .. urlEncode(token)
    local code, body, err, blocked, tried, headerBlocked = httpRequest(
        "GET", "/script", nil, headers, true, true
    )
    if code then return code, body end
    -- Solara rejects custom headers, and game:HttpGet cannot set Streaming:
    -- retry through request() with no headers at all, token in the query.
    local queryCode, queryBody, queryErr, queryBlocked = httpRequest(
        "GET", queryPath, nil, nil, true, true
    )
    if queryCode then return queryCode, queryBody end
    local lateErr, lateBlocked, lateHeaderBlocked
    if not headerBlocked then
        local lateCode, lateBody
        lateCode, lateBody, lateErr, lateBlocked, _, lateHeaderBlocked = httpRequest(
            "GET", queryPath, nil, nil, false, true
        )
        if lateCode then return lateCode, lateBody end
    end
    local getCode, getBody, getErr, getBlocked = gameHttpGet(ACTIVE_BASE .. queryPath)
    if getCode then return getCode, getBody end
    return nil, nil, lateErr or queryErr or getErr or err,
        blocked or queryBlocked or lateBlocked or getBlocked,
        headerBlocked or lateHeaderBlocked
end

local function chunkFailureMessage(index, attempts)
    if not index or not attempts or attempts < CONFIG.CHUNK_ATTEMPTS then
        return nil
    end
    return "chunk " .. tostring(index) .. " failed after "
        .. tostring(attempts) .. " attempts"
end

local function fetchScript(token)
    local authHeaders = {
        ["Authorization"] = "Bearer " .. token,
    }
    local queryPath = "/script?token=" .. urlEncode(token)

    local aCode, aBody, aErr, aBlocked, aHeaderBlocked, aIndex, aAttempts, aUnsupported =
        fetchScriptChunks("/script", authHeaders)
    if aCode == 200 then return aCode, aBody end
    if aUnsupported then return fetchScriptSingle(token) end
    if aCode then return aCode, aBody end

    local qCode, qBody, qErr, qBlocked, qHeaderBlocked, qIndex, qAttempts, qUnsupported =
        fetchScriptChunks(queryPath, nil)
    if qCode == 200 then return qCode, qBody end
    if qUnsupported then return fetchScriptSingle(token) end
    if qCode then return qCode, qBody end

    local sCode, sBody, sErr, sBlocked, sHeaderBlocked = fetchScriptSingle(token)
    if sCode then return sCode, sBody end
    return nil, nil, sErr or qErr or aErr,
        aBlocked or qBlocked or sBlocked,
        aHeaderBlocked or qHeaderBlocked or sHeaderBlocked,
        chunkFailureMessage(qIndex, qAttempts) or chunkFailureMessage(aIndex, aAttempts)
end

-- ---------------------------------------------------------------------------
-- UI (CoreGui, with fallbacks)
-- ---------------------------------------------------------------------------

-- AutoHub theme. Change these values to restyle the whole window.
local THEME = {
    background = Color3.fromRGB(13, 13, 13),
    panel = Color3.fromRGB(20, 20, 20),
    panelRaised = Color3.fromRGB(30, 30, 30),
    field = Color3.fromRGB(10, 10, 10),
    accent = Color3.fromRGB(231, 198, 106),
    accentHover = Color3.fromRGB(243, 214, 130),
    accentDark = Color3.fromRGB(217, 180, 90),
    onAccent = Color3.fromRGB(18, 14, 5),
    text = Color3.fromRGB(245, 245, 245),
    textMuted = Color3.fromRGB(154, 154, 154),
    placeholder = Color3.fromRGB(152, 128, 72),
    error = Color3.fromRGB(236, 138, 138),
    success = Color3.fromRGB(231, 198, 106),
    info = Color3.fromRGB(154, 154, 154),
    border = Color3.fromRGB(231, 198, 106),
    borderMuted = Color3.fromRGB(74, 64, 38),
    shadow = Color3.fromRGB(0, 0, 0),
    corner = UDim.new(0, 10),
    buttonCorner = UDim.new(0, 8),
    font = Enum and Enum.Font and Enum.Font.GothamBold or nil,
    fontBody = Enum and Enum.Font and Enum.Font.Gotham or nil,
}

local function addCorner(object, radius)
    local ok, corner = pcall(function()
        local item = Instance.new("UICorner")
        item.CornerRadius = radius
        item.Parent = object
        return item
    end)
    if ok then return corner end
end

local function addStroke(object, color, transparency, thickness)
    local ok, stroke = pcall(function()
        local item = Instance.new("UIStroke")
        item.Color = color
        item.Transparency = transparency or 0
        item.Thickness = thickness or 1
        item.Parent = object
        return item
    end)
    if ok then return stroke end
end

local function windowWidth(preferred)
    local width = preferred or 380
    pcall(function()
        local camera = workspace and workspace.CurrentCamera
        if camera and camera.ViewportSize then
            width = math.max(300, math.min(width, camera.ViewportSize.X - 28))
        end
    end)
    return width
end

local function guiParent()
    if type(gethui) == "function" then
        local ok, parent = pcall(gethui)
        if ok and parent then return parent end
    end
    local core = getService("CoreGui")
    if core then return core end
    local players = getService("Players")
    if players and players.LocalPlayer then
        local ok, playerGui = pcall(function() return players.LocalPlayer:FindFirstChild("PlayerGui") end)
        if ok and playerGui then return playerGui end
    end
    return nil
end

local function create(className, properties, parent)
    if not Instance then error("Instance API unavailable") end
    local object = Instance.new(className)
    for key, value in pairs(properties or {}) do
        object[key] = value
    end
    if parent then object.Parent = parent end
    return object
end

local function notify(title, message, accent)
    accent = accent or THEME.accent
    local parent = guiParent()
    if not parent then
        log(title .. ": " .. message)
        return
    end
    local ok = pcall(function()
        local width = windowWidth(380)
        local gui = create("ScreenGui", {
            Name = "KeyAuthMessage",
            ResetOnSpawn = false,
            IgnoreGuiInset = true,
            DisplayOrder = 999999,
            ZIndexBehavior = Enum and Enum.ZIndexBehavior and Enum.ZIndexBehavior.Sibling or nil,
        }, parent)

        local shadow = create("Frame", {
            Size = UDim2.new(0, width, 0, 176),
            Position = UDim2.new(0.5, 4, 0.5, 7),
            AnchorPoint = Vector2.new(0.5, 0.5),
            BackgroundColor3 = THEME.shadow,
            BackgroundTransparency = 0.5,
            BorderSizePixel = 0,
            ZIndex = 0,
        }, gui)
        addCorner(shadow, THEME.corner)

        local frame = create("Frame", {
            Size = UDim2.new(0, width, 0, 176),
            Position = UDim2.new(0.5, 0, 0.5, 0),
            AnchorPoint = Vector2.new(0.5, 0.5),
            BackgroundColor3 = THEME.panel,
            BorderSizePixel = 0,
            ClipsDescendants = true,
        }, gui)
        addCorner(frame, THEME.corner)
        addStroke(frame, THEME.border, 0.45, 1)

        create("Frame", {
            Size = UDim2.new(1, -2, 0, 3),
            Position = UDim2.new(0, 1, 0, 0),
            BackgroundColor3 = accent,
            BorderSizePixel = 0,
        }, frame)

        create("TextLabel", {
            Size = UDim2.new(1, -40, 0, 26),
            Position = UDim2.new(0, 20, 0, 18),
            BackgroundTransparency = 1,
            Text = title,
            TextColor3 = THEME.accent,
            TextSize = 17,
            Font = THEME.font,
            TextXAlignment = Enum and Enum.TextXAlignment and Enum.TextXAlignment.Left or nil,
        }, frame)

        create("TextLabel", {
            Size = UDim2.new(1, -40, 0, 62),
            Position = UDim2.new(0, 20, 0, 50),
            BackgroundTransparency = 1,
            Text = message,
            TextWrapped = true,
            TextColor3 = (accent ~= THEME.accent and accent) or THEME.textMuted,
            TextSize = 13,
            Font = THEME.fontBody,
            TextXAlignment = Enum and Enum.TextXAlignment and Enum.TextXAlignment.Left or nil,
            TextYAlignment = Enum and Enum.TextYAlignment and Enum.TextYAlignment.Top or nil,
        }, frame)

        local button = create("TextButton", {
            Size = UDim2.new(0, 96, 0, 32),
            Position = UDim2.new(0.5, -48, 1, -46),
            BackgroundColor3 = THEME.accent,
            Text = "OK",
            TextColor3 = THEME.onAccent,
            TextSize = 14,
            AutoButtonColor = false,
            Font = THEME.font,
        }, frame)
        addCorner(button, THEME.buttonCorner)
        pcall(function()
            button.MouseEnter:Connect(function()
                button.BackgroundColor3 = THEME.accentHover
            end)
            button.MouseLeave:Connect(function()
                button.BackgroundColor3 = THEME.accent
            end)
        end)
        button.MouseButton1Click:Connect(function()
            pcall(function() gui:Destroy() end)
        end)
    end)
    if not ok then log(title .. ": " .. message) end
end

local function startNetworkWatchdog(onTimeout, seconds)
    local state = { done = false, cancelled = false }
    local delayFn = (task and task.delay) or delay
    local generation = 0
    local function schedule(wait)
        generation = generation + 1
        local mine = generation
        pcall(function()
            if type(delayFn) == "function" then
                delayFn(wait, function()
                    if state.done or state.cancelled or mine ~= generation then return end
                    state.cancelled = true
                    pcall(onTimeout)
                end)
            end
        end)
    end
    state.bump = function(wait)
        schedule(wait or seconds or CONFIG.NETWORK_TIMEOUT or 12)
    end
    schedule(seconds or CONFIG.NETWORK_TIMEOUT or 12)
    return state
end

local function showKeyPrompt(hwid)
    local parent = guiParent()
    if not parent then
        notify("AutoHub", "No cached license key and the UI is unavailable. "
            .. "Set getgenv().KeyAuth_Key or create " .. dataPath(CONFIG.KEY_FILE) .. ".", nil)
        return
    end
    local busy = false
    local status

    local ok = pcall(function()
        local width = windowWidth(380)
        local height = 258
        local gui = create("ScreenGui", {
            Name = "KeyAuthPrompt",
            ResetOnSpawn = false,
            IgnoreGuiInset = true,
            DisplayOrder = 999999,
        }, parent)

        local shadow = create("Frame", {
            Size = UDim2.new(0, width, 0, height),
            Position = UDim2.new(0.5, 4, 0.5, 7),
            AnchorPoint = Vector2.new(0.5, 0.5),
            BackgroundColor3 = THEME.shadow,
            BackgroundTransparency = 0.5,
            BorderSizePixel = 0,
            ZIndex = 0,
        }, gui)
        addCorner(shadow, THEME.corner)

        local frame = create("Frame", {
            Size = UDim2.new(0, width, 0, height),
            Position = UDim2.new(0.5, 0, 0.5, 0),
            AnchorPoint = Vector2.new(0.5, 0.5),
            BackgroundColor3 = THEME.panel,
            BorderSizePixel = 0,
            ClipsDescendants = true,
            Active = true,
        }, gui)
        addCorner(frame, THEME.corner)
        addStroke(frame, THEME.border, 0.45, 1)

        local header = create("Frame", {
            Size = UDim2.new(1, -96, 0, 64),
            Position = UDim2.new(0, 0, 0, 0),
            BackgroundTransparency = 1,
            BorderSizePixel = 0,
            Active = true,
        }, frame)

        create("TextLabel", {
            Size = UDim2.new(1, 0, 0, 30),
            Position = UDim2.new(0, 20, 0, 14),
            BackgroundTransparency = 1,
            Text = "AutoHub",
            TextColor3 = THEME.accent,
            TextSize = 22,
            Font = THEME.font,
            TextXAlignment = Enum and Enum.TextXAlignment and Enum.TextXAlignment.Left or nil,
        }, header)

        create("TextLabel", {
            Size = UDim2.new(1, 0, 0, 16),
            Position = UDim2.new(0, 20, 0, 44),
            BackgroundTransparency = 1,
            Text = "pity farmer v2",
            TextColor3 = THEME.textMuted,
            TextSize = 11,
            Font = THEME.fontBody,
            TextXAlignment = Enum and Enum.TextXAlignment and Enum.TextXAlignment.Left or nil,
        }, header)

        local close = create("TextButton", {
            Size = UDim2.new(0, 26, 0, 26),
            Position = UDim2.new(1, -44, 0, 16),
            BackgroundColor3 = THEME.panel,
            Text = "X",
            TextColor3 = THEME.accent,
            TextSize = 13,
            AutoButtonColor = false,
            Font = THEME.font,
        }, frame)
        addCorner(close, UDim.new(0, 6))
        addStroke(close, THEME.border, 0.35, 1)
        pcall(function()
            close.MouseEnter:Connect(function()
                close.BackgroundColor3 = THEME.accent
                close.TextColor3 = THEME.onAccent
            end)
            close.MouseLeave:Connect(function()
                close.BackgroundColor3 = THEME.panel
                close.TextColor3 = THEME.accent
            end)
        end)
        close.MouseButton1Click:Connect(function()
            pcall(function() gui:Destroy() end)
        end)

        local function enableDrag()
            local dragging = false
            local dragStart
            local startPos
            header.InputBegan:Connect(function(inputObject, gameProcessed)
                if gameProcessed then return end
                local kind = inputObject.UserInputType
                if kind == Enum.UserInputType.MouseButton1
                    or kind == Enum.UserInputType.Touch then
                    dragging = true
                    dragStart = inputObject.Position
                    startPos = frame.Position
                end
            end)
            header.InputChanged:Connect(function(inputObject)
                if not dragging then return end
                local kind = inputObject.UserInputType
                if kind == Enum.UserInputType.MouseMovement
                    or kind == Enum.UserInputType.Touch then
                    local delta = inputObject.Position - dragStart
                    frame.Position = UDim2.new(
                        startPos.X.Scale,
                        startPos.X.Offset + delta.X,
                        startPos.Y.Scale,
                        startPos.Y.Offset + delta.Y
                    )
                end
            end)
            header.InputEnded:Connect(function(inputObject)
                local kind = inputObject.UserInputType
                if kind == Enum.UserInputType.MouseButton1
                    or kind == Enum.UserInputType.Touch then
                    dragging = false
                end
            end)
            return true
        end
        local dragOk = pcall(enableDrag)
        if not dragOk then
            pcall(function()
                frame.Active = true
                frame.Draggable = true
            end)
        end

        create("Frame", {
            Size = UDim2.new(1, -40, 0, 1),
            Position = UDim2.new(0, 20, 0, 68),
            BackgroundColor3 = THEME.borderMuted,
            BorderSizePixel = 0,
        }, frame)

        local box = create("TextBox", {
            Size = UDim2.new(1, -40, 0, 42),
            Position = UDim2.new(0, 20, 0, 78),
            BackgroundColor3 = THEME.field,
            TextColor3 = THEME.text,
            PlaceholderText = "Enter your license key",
            PlaceholderColor3 = THEME.placeholder,
            Text = "",
            TextSize = 14,
            ClearTextOnFocus = false,
            ClipsDescendants = true,
            Font = THEME.fontBody,
            TextXAlignment = Enum and Enum.TextXAlignment and Enum.TextXAlignment.Left or nil,
        }, frame)
        addCorner(box, THEME.buttonCorner)
        local boxStroke = addStroke(box, THEME.borderMuted, 0.15, 1)

        local function setFocused(focused)
            if not boxStroke then return end
            pcall(function()
                boxStroke.Color = focused and THEME.accent or THEME.borderMuted
                boxStroke.Transparency = focused and 0 or 0.15
            end)
        end
        pcall(function()
            box.Focused:Connect(function() setFocused(true) end)
        end)

        local function fitKeyText()
            local length = #box.Text
            if length > 34 then
                box.TextSize = 10
            elseif length > 26 then
                box.TextSize = 12
            else
                box.TextSize = 14
            end
        end
        pcall(function()
            box:GetPropertyChangedSignal("Text"):Connect(fitKeyText)
        end)

        status = create("TextLabel", {
            Size = UDim2.new(1, -40, 0, 52),
            Position = UDim2.new(0, 20, 0, 128),
            BackgroundTransparency = 1,
            Text = "Your key is bound to this PC on first use.",
            TextColor3 = THEME.info,
            TextSize = 11,
            TextWrapped = true,
            Font = THEME.fontBody,
            TextXAlignment = Enum and Enum.TextXAlignment and Enum.TextXAlignment.Left or nil,
            TextYAlignment = Enum and Enum.TextYAlignment and Enum.TextYAlignment.Top or nil,
        }, frame)

        local button = create("TextButton", {
            Size = UDim2.new(0, 160, 0, 38),
            Position = UDim2.new(0, 20, 1, -56),
            BackgroundColor3 = THEME.accent,
            Text = "Activate",
            TextColor3 = THEME.onAccent,
            TextSize = 14,
            AutoButtonColor = false,
            Font = THEME.font,
        }, frame)
        addCorner(button, THEME.buttonCorner)

        local cancel = create("TextButton", {
            Size = UDim2.new(0, 90, 0, 38),
            Position = UDim2.new(1, -110, 1, -56),
            BackgroundColor3 = THEME.panelRaised,
            Text = "Cancel",
            TextColor3 = THEME.textMuted,
            TextSize = 13,
            AutoButtonColor = false,
            Font = THEME.fontBody,
        }, frame)
        addCorner(cancel, THEME.buttonCorner)
        addStroke(cancel, THEME.borderMuted, 0.3, 1)

        pcall(function()
            button.MouseEnter:Connect(function()
                if not busy then button.BackgroundColor3 = THEME.accentHover end
            end)
            button.MouseLeave:Connect(function()
                if not busy then button.BackgroundColor3 = THEME.accent end
            end)
            cancel.MouseEnter:Connect(function()
                cancel.BackgroundColor3 = THEME.panel
                cancel.TextColor3 = THEME.text
            end)
            cancel.MouseLeave:Connect(function()
                cancel.BackgroundColor3 = THEME.panelRaised
                cancel.TextColor3 = THEME.textMuted
            end)
        end)

        local function setStatus(text, color)
            if status then
                status.Text = text
                status.TextColor3 = color or THEME.info
            end
        end

        local function finishWithError(result)
            busy = false
            button.Text = "Activate"
            button.BackgroundColor3 = THEME.accent
            button.TextColor3 = THEME.onAccent
            setStatus(messageFor(result.status, result.message), THEME.error)
        end

        local function submit()
            if busy then return end
            local key = trim(box.Text)
            if #key < 8 then
                setStatus("Enter a valid license key.", THEME.error)
                return
            end
            busy = true
            button.Text = "Checking..."
            button.BackgroundColor3 = THEME.panelRaised
            button.TextColor3 = THEME.accent
            setStatus("Contacting the license server...", THEME.info)
            pcall(waitFn, 0.05)
            debugLog("activation request (key length " .. tostring(#key) .. ")")

            local timeout = CONFIG.NETWORK_TIMEOUT or 12
            local network = startNetworkWatchdog(function()
                debugLog("network timeout after " .. tostring(timeout) .. "s")
                busy = false
                pcall(function() gui:Destroy() end)
                notify("AutoHub", "Network timeout after " .. tostring(timeout)
                    .. "s. Check your connection and run the loader again.", THEME.error)
            end)
            if network.cancelled then return end

            local result = activateKey(key, hwid)
            if network.cancelled then return end
            if not result.ok then
                network.done = true
                finishWithError(result)
                return
            end

            debugLog("activation ok, token " .. tostring(#result.token) .. " chars")
            saveCachedKey(key)
            setStatus("Activated. Loading script...", THEME.success)
            pcall(waitFn, 0.05)
            timeout = CONFIG.DOWNLOAD_TIMEOUT or 90
            network.bump(timeout)
            local loaded, loadError = downloadAndRun(result.token, function()
                return network.cancelled
            end)
            if network.cancelled then return end
            network.done = true
            if loaded then
                debugLog("loader finished, closing window")
                pcall(function() gui:Destroy() end)
            else
                finishWithError({ status = "script_error", message = loadError })
            end
        end

        button.MouseButton1Click:Connect(submit)
        cancel.MouseButton1Click:Connect(function()
            pcall(function() gui:Destroy() end)
        end)
        box.FocusLost:Connect(function(enterPressed)
            setFocused(false)
            if enterPressed then submit() end
        end)

        pcall(function() box:CaptureFocus() end)
    end)

    if not ok then
        notify("AutoHub", "Could not create the key prompt. Set getgenv().KeyAuth_Key instead.", nil)
    end
end

-- ---------------------------------------------------------------------------
-- Activation / script download
-- ---------------------------------------------------------------------------
function activateKey(key, hwid)
    local body = encodeJson({
        key = key,
        hwid = hwid,
        note = "loader/" .. CONFIG.LOADER_VERSION,
    })
    local code, raw, transportError, blocked, tried, headerBlocked = httpRequest(
        "POST", "/activate", body
    )
    if not code then
        local query = "?key=" .. urlEncode(key)
            .. "&hwid=" .. urlEncode(hwid)
            .. "&note=" .. urlEncode("loader/" .. CONFIG.LOADER_VERSION)
        local getCode, getRaw, getErr, getBlocked, getHeaderBlocked = httpGet(
            "/activate" .. query
        )
        code, raw = getCode, getRaw
        transportError = getErr or transportError
        blocked = getBlocked or blocked
        headerBlocked = getHeaderBlocked or headerBlocked
    end
    if not code then
        log("Transport error: " .. tostring(transportError))
        local status = "network"
        if headerBlocked then
            status = "header_blocked"
        elseif blocked then
            status = "http_blocked"
        end
        return { ok = false, status = status }
    end
    local data = decodeJson(raw)
    if not data then
        return {
            ok = false,
            status = "server_error",
            message = "Unexpected server response (HTTP " .. tostring(code) .. ").",
        }
    end
    if data.ok == true and type(data.token) == "string" and #data.token > 0 then
        return { ok = true, token = data.token, script = data.script }
    end
    local status = data.error or data.status or "server_error"
    return { ok = false, status = status, message = data.message }
end

function downloadAndRun(token, cancelledFn)
    local function cancelled()
        return type(cancelledFn) == "function" and cancelledFn() == true
    end

    local attempts = CONFIG.FETCH_ATTEMPTS or 2
    local payload
    local lastMessage = "Could not download the script."
    for attempt = 1, attempts do
        if cancelled() then return false, "Cancelled.", false, "cancelled" end
        debugLog("download attempt " .. tostring(attempt) .. "/" .. tostring(attempts))
        local code, body, err, blocked, headerBlocked, detail = fetchScript(token)
        if cancelled() then return false, "Cancelled.", false, "cancelled" end

        if code == 200 and type(body) == "string" and #body > 0 then
            payload = body
            break
        end

        local retryable = false
        if not code then
            log("Transport error: " .. tostring(err))
            if detail then
                lastMessage = detail
            elseif headerBlocked then
                lastMessage = messageFor("header_blocked")
            else
                lastMessage = messageFor(blocked and "http_blocked" or "network")
            end
            retryable = not blocked
        else
            local data = type(body) == "string" and decodeJson(body) or nil
            if data then
                lastMessage = messageFor(data.error or data.status, data.message)
                retryable = code >= 500 or code == 408 or code == 429
            elseif code == 401 or code == 403 then
                lastMessage = messageFor("invalid_token")
            elseif code == 200 then
                lastMessage = "The server returned an empty script (HTTP 200)."
                retryable = true
            else
                lastMessage = "Could not download the script (HTTP " .. tostring(code) .. ")."
                retryable = code >= 500 or code == 408 or code == 429
            end
        end

        if not retryable or attempt == attempts then
            return false, lastMessage, retryable, "download"
        end
        debugLog("download failed: " .. tostring(lastMessage) .. " - retrying")
        pcall(waitFn, CONFIG.RETRY_DELAY or 0.8)
    end

    if not payload then
        return false, lastMessage, false, "download"
    end

    debugLog("script bytes " .. tostring(#payload))
    if #payload > 1048576 then
        debugLog("large script (" .. tostring(#payload) .. " bytes), compiling may take a moment")
    end
    if payload:find("\0", 1, true) then
        return false, "The downloaded script is corrupted (contains null bytes). "
            .. "Re-upload scripts/main.lua.", false, "download"
    end
    if payload:sub(1, 3) == "\239\187\191" then
        payload = payload:sub(4)
    end

    local compileFn
    local compileName
    if type(loadstring) == "function" then
        compileFn, compileName = loadstring, "loadstring"
    elseif type(load) == "function" then
        compileFn, compileName = load, "load"
    end
    if not compileFn then
        return false, "This executor exposes neither loadstring nor load, "
            .. "so the protected script cannot run.", false, "compile"
    end

    debugLog("compiling " .. tostring(#payload) .. " bytes with " .. compileName)
    local okCompile, chunk, compileError = pcall(compileFn, payload, "=keyauth_script")
    if not okCompile then
        local reason = firstLine(chunk)
        log("Compilation blocked: " .. reason)
        return false, "This executor blocked script compilation (" .. reason
            .. "). Use another executor or enable script execution.", false, "compile"
    end
    if type(chunk) ~= "function" then
        local reason = firstLine(compileError)
        log("Compile error: " .. reason)
        return false, "Script failed to compile (" .. tostring(#payload) .. " bytes): "
            .. reason, false, "compile"
    end
    debugLog("compile ok")

    if cancelled() then return false, "Cancelled.", false, "cancelled" end

    local immediate = true
    local execError
    local finished = false
    local function runner()
        local ok, runError = pcall(chunk)
        finished = true
        if ok then return end
        execError = tostring(runError)
        log("Script runtime error: " .. execError)
        if not immediate then
            notify("AutoHub", "Script runtime error: " .. firstLine(execError)
                .. "\nThe script stopped. Check the executor console for the full traceback.",
                THEME.error)
        end
    end

    debugLog("executing script")
    local started = false
    local startError
    if task and type(task.spawn) == "function" then
        local okSpawn, spawnError = pcall(task.spawn, runner)
        if okSpawn then started = true else startError = spawnError end
    elseif type(coroutine) == "table" and type(coroutine.create) == "function" then
        local thread = coroutine.create(runner)
        local okResume, resumeError = coroutine.resume(thread)
        if okResume then started = true else startError = resumeError end
    else
        local okRun, runError = pcall(runner)
        if okRun then started = true else startError = runError end
    end
    immediate = false

    if not started then
        local reason = firstLine(startError or "unknown error")
        log("Could not start script: " .. reason)
        return false, "Could not start the script in this executor: " .. reason,
            false, "execute"
    end
    if execError then
        return false, "Script error: " .. firstLine(execError), false, "execute"
    end
    debugLog(finished and "script completed" or "script running in background")
    return true
end

local function resolveBase()
    local base = type(overrideBase) == "string" and overrideBase or CONFIG.BASE_URL
    if type(base) ~= "string" then return nil end
    base = base:gsub("^%s+", ""):gsub("%s+$", "")
    if base == "" or base:find(PLACEHOLDER, 1, true) then
        base = tostring(FIXED_BASE_URL or "")
        base = base:gsub("^%s+", ""):gsub("%s+$", "")
    end
    if base == "" then return nil end
    base = base:gsub("/+$", "")
    if not base:match("^https?://") then return nil end
    return base
end

ACTIVE_BASE = resolveBase()

local function start()
    if not ACTIVE_BASE then
        notify("AutoHub - configuration error",
            "The loader was not configured with a server URL. "
            .. "Host loader.lua via GET /loader or set getgenv().KeyAuth_BaseUrl.", nil)
        return
    end

    ensureFolder()
    local hwid = getHwid()
    local key = loadCachedKey()
    if key == "" and type(overrideKey) == "string" then
        key = trim(overrideKey)
    end
    if key == "" then
        showKeyPrompt(hwid)
        return
    end

    debugLog("loader start " .. CONFIG.LOADER_VERSION .. ", executor "
        .. (EXECUTOR_NAME ~= "" and EXECUTOR_NAME or "unknown")
        .. (IS_SOLARA and " (Solara profile)" or "") .. ", cached key yes")
    local timeout = CONFIG.NETWORK_TIMEOUT or 12
    local network = startNetworkWatchdog(function()
        debugLog("network timeout after " .. tostring(timeout) .. "s")
        notify("AutoHub", "Network timeout after " .. tostring(timeout)
            .. "s. Check your connection and run the loader again.", THEME.error)
    end)
    if network.cancelled then return end

    local result = activateKey(key, hwid)
    if network.cancelled then return end
    if not result.ok then
        network.done = true
        if result.status == "invalid_key" then
            deleteFile(dataPath(CONFIG.KEY_FILE))
        end
        notify("AutoHub", messageFor(result.status, result.message),
            THEME.error)
        return
    end

    debugLog("activation ok, token " .. tostring(#result.token) .. " chars")
    saveCachedKey(key)
    timeout = CONFIG.DOWNLOAD_TIMEOUT or 90
    network.bump(timeout)
    local ok, loadError = downloadAndRun(result.token, function()
        return network.cancelled
    end)
    network.done = true
    if network.cancelled then return end
    if not ok then
        notify("AutoHub", tostring(loadError), THEME.error)
    else
        debugLog("loader finished")
    end
end

start()
