--[[
Local Wi-Fi QR Pairing for Cloud Storage — Tomedown by Manuel B.

Starts a short-lived local HTTP server on the reader's Wi-Fi interface with a
one-time random token in the URL, displays a QR code via KOReader's QRWidget,
and serves a mobile-friendly configuration form so users can paste cloud
credentials (Koofr, Nextcloud, WebDAV, Dropbox, FTP) from their phone instead
of typing them on an e-ink keyboard.

Saved servers are written directly to KOReader's native cloudstorage.lua
(`cs_servers`) and selected as Tomedown's cloud destination, so existing upload,
download, and 3-way merge code works unchanged.
]]

local _ = require("tomedown_i18n")
local shared = require("tomedown_shared")

local M = {}

M.SESSION_TIMEOUT = 300 -- seconds (5 minutes)
M.POLL_INTERVAL = 0.15  -- seconds
M.PREFERRED_PORT = 8765

-- ---------------------------------------------------------------------------
-- Pure helpers (unit-testable without KOReader UI or network)
-- ---------------------------------------------------------------------------

function M.generateToken()
    local f = io.open("/dev/urandom", "rb")
    if f then
        local bytes = f:read(8)
        f:close()
        if bytes and #bytes == 8 then
            local hex = {}
            for i = 1, 8 do
                hex[i] = string.format("%02x", bytes:byte(i))
            end
            return table.concat(hex)
        end
    end
    math.randomseed(os.time() + math.floor(os.clock() * 100000))
    local hex = {}
    for i = 1, 16 do
        hex[i] = string.format("%x", math.random(0, 15))
    end
    return table.concat(hex)
end

function M.urlDecode(s)
    if type(s) ~= "string" then
        return ""
    end
    s = s:gsub("+", " ")
    s = s:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end)
    return s
end

function M.parseFormBody(body)
    local out = {}
    if type(body) ~= "string" or body == "" then
        return out
    end
    for pair in body:gmatch("[^&]+") do
        local k, v = pair:match("^([^=]*)=?(.*)$")
        if k and k ~= "" then
            out[M.urlDecode(k)] = M.urlDecode(v or "")
        end
    end
    return out
end

function M.parseHttpRequest(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil
    end
    local head, body = raw:match("^(.-)\r\n\r\n(.*)$")
    if not head then
        head, body = raw:match("^(.-)\n\n(.*)$")
    end
    if not head then
        head, body = raw, ""
    end
    local req_line = head:match("^([^\r\n]+)")
    if not req_line then
        return nil
    end
    local method, target = req_line:match("^(%u+)%s+(%S+)")
    if not method or not target then
        return nil
    end
    local path = target:match("^([^?]+)") or target
    local headers = {}
    for line in head:gmatch("[^\r\n]+") do
        local k, v = line:match("^([^:%s]+):%s*(.-)%s*$")
        if k then
            headers[k:lower()] = v
        end
    end
    return {
        method = method,
        path = path,
        headers = headers,
        body = body or "",
    }
end

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function stripControls(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("[%z\r\n]", ""))
end

local function cleanField(s)
    return trim(stripControls(s))
end

local function normalizeFolder(folder)
    local f = trim(folder)
    if f == "" or f == "/" then
        return "/"
    end
    if f:sub(1, 1) ~= "/" then
        f = "/" .. f
    end
    f = f:gsub("/+$", "")
    return f ~= "" and f or "/"
end

local function escapeHtml(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("&", "&amp;")
             :gsub("<", "&lt;")
             :gsub(">", "&gt;")
             :gsub('"', "&quot;")
             :gsub("'", "&#39;"))
end

--- Infer UI preset and non-secret prefill values from an existing server entry.
--- Never exposes stored passwords or tokens in the HTML form.
function M.prefillFromServer(server, remote_folder)
    if type(server) ~= "table" or not server.type then
        return {}
    end
    local provider = "webdav"
    local addr = trim(server.address)
    if server.type == "dropbox" then
        provider = "dropbox"
    elseif server.type == "ftp" then
        provider = "ftp"
    elseif addr:lower():find("koofr%.net", 1) then
        provider = "koofr"
    elseif addr:lower():find("remote%.php/dav", 1) or trim(server.name):lower():find("nextcloud", 1, true) then
        provider = "nextcloud"
    end
    local folder = trim(remote_folder)
    if folder == "" then
        folder = trim(server.url)
    end
    if folder == "" then
        folder = "/Tomedown"
    end
    return {
        provider = provider,
        name = trim(server.name),
        address = addr,
        username = trim(server.username),
        folder = folder,
    }
end

--- Validate form fields from the mobile setup page and build a KOReader
--- cloudstorage server entry + optional remote_folder string.
--- Returns: server_table, remote_folder_str, err_msg
function M.validateAndBuildServer(fields)
    fields = type(fields) == "table" and fields or {}
    local provider = cleanField(fields.provider):lower()
    local name = cleanField(fields.name)
    local address = cleanField(fields.address):gsub("/+$", "")
    local username = cleanField(fields.username)
    local password = cleanField(fields.password)
    local folder = normalizeFolder(stripControls(fields.folder))

    if provider == "koofr" then
        if name == "" then name = "Koofr" end
        if address == "" then address = "https://app.koofr.net/dav/Koofr" end
        if not address:match("^https?://") then
            return nil, nil, "Please enter a valid Koofr WebDAV URL starting with https://."
        end
        if username == "" then
            return nil, nil, "Please enter your Koofr email or username."
        end
        if password == "" then
            return nil, nil, "Please enter your Koofr app password."
        end
        return {
            name = name,
            type = "webdav",
            address = address,
            username = username,
            password = password,
            url = folder,
        }, (folder ~= "/" and folder or ""), nil

    elseif provider == "nextcloud" or provider == "webdav" then
        if name == "" then
            name = (provider == "nextcloud") and "Nextcloud" or "WebDAV"
        end
        if address == "" or not address:match("^https?://") then
            return nil, nil, "Please enter a valid WebDAV URL starting with https:// or http://."
        end
        if username == "" then
            return nil, nil, "Please enter your username."
        end
        if password == "" then
            return nil, nil, "Please enter your password or app password."
        end
        return {
            name = name,
            type = "webdav",
            address = address,
            username = username,
            password = password,
            url = folder,
        }, (folder ~= "/" and folder or ""), nil

    elseif provider == "dropbox" then
        if name == "" then name = "Dropbox" end
        if password == "" then
            return nil, nil, "Please enter your Dropbox access token."
        end
        -- Dropbox API v2 uses empty string "" for root rather than "/"
        local dbx_url = (folder ~= "/" and folder or "")
        return {
            name = name,
            type = "dropbox",
            password = password,
            url = dbx_url,
        }, dbx_url, nil

    elseif provider == "ftp" then
        if name == "" then name = "FTP" end
        if address == "" then
            return nil, nil, "Please enter the FTP server address."
        end
        if not address:match("^ftps?://") then
            address = "ftp://" .. address
        end
        return {
            name = name,
            type = "ftp",
            address = address,
            username = username,
            password = password,
            url = folder,
        }, (folder ~= "/" and folder or ""), nil
    end

    return nil, nil, "Unsupported cloud provider."
end

--- Upsert a server entry into KOReader's cs_servers array (in-place).
function M.upsertCloudServer(cs_servers, server)
    if type(cs_servers) ~= "table" then
        cs_servers = {}
    end
    for i, existing in ipairs(cs_servers) do
        if existing.name == server.name and existing.type == server.type then
            cs_servers[i] = server
            return cs_servers
        end
    end
    cs_servers[#cs_servers + 1] = server
    return cs_servers
end

-- Brand mark matching assets/appbar.tomedown.svg (ribbon in Tomedown amber)
local BRAND_LOGO_SVG = [[<svg class="brand-mark" width="32" height="32" viewBox="0 0 48 48" aria-hidden="true">
  <path d="M12.5 5.5 L35.5 5.5 C37.433 5.5 39 7.067 39 9 L39 39 C39 40.933 37.433 42.5 35.5 42.5 L12.5 42.5 C10.567 42.5 9 40.933 9 39 L9 9 C9 7.067 10.567 5.5 12.5 5.5 Z" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linejoin="round"/>
  <polygon points="33.909,5.5 33.909,13.822 31.883,12.23 29.857,13.822 29.857,5.5" fill="var(--color-accent)"/>
  <line x1="24" y1="15" x2="24" y2="26" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"/>
  <polyline points="19,21.5 24,26.5 29,21.5" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/>
  <line x1="17.5" y1="33" x2="30.5" y2="33" stroke="var(--color-accent)" stroke-width="2.6" stroke-linecap="round"/>
</svg>]]

local SHARED_CSS = [[
  :root {
    color-scheme: light dark;
    --color-paper: #faf6ee;
    --color-paper-2: #f4ecd8;
    --color-paper-3: #ede5d3;
    --color-surface: #fffdf9;
    --color-ink: #1e1e1e;
    --color-ink-2: #524d45;
    --color-muted: #6e6759;
    --color-rule: #e6decb;
    --color-rule-strong: #d4cab4;
    --color-accent: #f0b00a;
    --color-accent-hover: #dfa106;
    --color-accent-ink: #1e1e1e;
    --color-accent-text: #9a6e00;
    --color-focus: #bc8a0a;
    --color-err: #b42318;
    --color-err-bg: #fef3f2;
    --color-err-rule: #fecdca;
    --color-ok: #166534;
    --color-ok-bg: #f0fdf4;
    --color-ok-rule: #bbf7d0;
    --ease-out: cubic-bezier(0.23, 1, 0.32, 1);
    --font-display: "Instrument Serif", Georgia, "Iowan Old Style", "Times New Roman", serif;
    --font-body: "Instrument Sans", system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    --font-mono: "JetBrains Mono", ui-monospace, "SF Mono", Menlo, Consolas, monospace;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --color-paper: #1e1e1e;
      --color-paper-2: #252422;
      --color-paper-3: #2c2b28;
      --color-surface: #252422;
      --color-ink: #faf6ee;
      --color-ink-2: #cfc7b8;
      --color-muted: #9e978b;
      --color-rule: #34322e;
      --color-rule-strong: #4a4740;
      --color-accent: #f0b00a;
      --color-accent-hover: #f8c82e;
      --color-accent-ink: #1e1e1e;
      --color-accent-text: #f8c82e;
      --color-focus: #f0b00a;
      --color-err: #fca5a5;
      --color-err-bg: #361717;
      --color-err-rule: #7f1d1d;
      --color-ok: #86efac;
      --color-ok-bg: #142a1d;
      --color-ok-rule: #166534;
    }
  }
  *, *::before, *::after { box-sizing: border-box; }
  html { -webkit-text-size-adjust: 100%; }
  body {
    margin: 0;
    min-height: 100svh;
    padding: 24px 16px 36px;
    font: 16px/1.5 var(--font-body);
    background: var(--color-paper);
    color: var(--color-ink);
    accent-color: var(--color-focus);
  }
  .wrap { max-width: 480px; margin: 0 auto; }
  .header {
    display: flex;
    flex-direction: column;
    align-items: center;
    text-align: center;
    gap: 6px;
    margin-bottom: 16px;
  }
  .brand-logo {
    display: block;
    width: 156px;
    max-width: 55%;
    height: auto;
    margin: 0 auto 8px;
    opacity: 0.92;
  }
  .brand-logo.invert-dark { width: 136px; }
  @media (prefers-color-scheme: dark) {
    .brand-logo.invert-dark { filter: invert(1) brightness(0.95); }
  }
  .brand-mark { display: block; margin: 0 auto 8px; color: var(--color-ink); }
  .brand-title {
    margin: 0;
    font: 400 2.1rem/1.1 var(--font-display);
    letter-spacing: -0.02em;
    color: var(--color-ink);
  }
  .brand-sub {
    margin: 0;
    max-width: 38ch;
    font-size: 0.98rem;
    line-height: 1.45;
    color: var(--color-muted);
  }
  .badge-wrap {
    display: flex;
    justify-content: center;
    margin-bottom: 16px;
  }
  .badge {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 4px 11px;
    border-radius: 999px;
    background: var(--color-paper-2);
    border: 1px solid var(--color-rule);
    font-size: 0.78rem;
    color: var(--color-ink-2);
  }
  .badge-dot {
    width: 7px;
    height: 7px;
    border-radius: 50%;
    background: var(--color-accent);
  }
  .card {
    background: var(--color-surface);
    border: 1px solid var(--color-rule);
    border-top: 3px solid var(--color-accent);
    border-radius: 12px;
    padding: 22px 20px;
    box-shadow: 0 1px 2px rgba(30, 30, 30, 0.04), 0 10px 28px rgba(30, 30, 30, 0.06);
    animation: cardIn 240ms var(--ease-out) both;
  }
  @keyframes cardIn {
    from { opacity: 0; transform: translateY(6px); }
    to { opacity: 1; transform: translateY(0); }
  }
  .pills {
    display: flex;
    flex-wrap: wrap;
    justify-content: center;
    gap: 6px;
    padding: 5px;
    margin-bottom: 18px;
    background: var(--color-paper-2);
    border: 1px solid var(--color-rule);
    border-radius: 10px;
  }
  .pill {
    flex: 1 1 auto;
    min-width: 78px;
    border: 1px solid transparent;
    background: transparent;
    color: var(--color-ink-2);
    padding: 9px 10px;
    border-radius: 7px;
    font: 600 0.86rem/1 var(--font-body);
    cursor: pointer;
    transition: background-color 140ms var(--ease-out), color 140ms var(--ease-out), border-color 140ms var(--ease-out), transform 120ms var(--ease-out);
  }
  .pill:hover { color: var(--color-ink); }
  .pill:active { transform: scale(0.97); }
  .pill[aria-selected="true"] {
    background: var(--color-accent);
    color: var(--color-accent-ink);
    border-color: var(--color-accent);
    box-shadow: 0 1px 2px rgba(30, 30, 30, 0.08);
  }
  .pill:focus-visible, .btn:focus-visible, .toggle-pw:focus-visible {
    outline: 2px solid var(--color-focus);
    outline-offset: 2px;
  }
  input:focus-visible {
    outline: none;
    border-color: var(--color-focus);
    box-shadow: 0 0 0 3px color-mix(in srgb, var(--color-focus) 22%, transparent);
  }
  .field { margin-top: 14px; }
  .field:first-of-type { margin-top: 0; }
  label.fld-lbl {
    display: block;
    font-size: 0.85rem;
    font-weight: 600;
    color: var(--color-ink);
    margin-bottom: 3px;
  }
  .hint {
    font-size: 0.8rem;
    line-height: 1.4;
    color: var(--color-muted);
    margin: 0 0 6px;
  }
  .hint:empty { display: none; }
  .hint a {
    color: var(--color-accent-text);
    font-weight: 600;
    text-underline-offset: 2px;
  }
  input[type="text"], input[type="password"], input[type="url"] {
    width: 100%;
    padding: 10px 12px;
    border: 1px solid var(--color-rule-strong);
    border-radius: 8px;
    background: var(--color-paper);
    color: var(--color-ink);
    font: 16px/1.35 var(--font-body);
    transition: border-color 140ms var(--ease-out), background-color 140ms var(--ease-out);
  }
  input.mono { font-family: var(--font-mono); font-size: 0.92rem; }
  input:is(:user-invalid, .user-invalid-fallback) {
    border-color: var(--color-err);
    background: var(--color-err-bg);
  }
  .pw-wrap { position: relative; display: flex; align-items: center; }
  .pw-wrap input { padding-right: 64px; }
  .toggle-pw {
    position: absolute;
    right: 6px;
    padding: 5px 9px;
    border: 1px solid var(--color-rule);
    border-radius: 6px;
    background: var(--color-paper-2);
    color: var(--color-ink-2);
    font: 600 0.78rem/1 var(--font-body);
    cursor: pointer;
    transition: background-color 140ms var(--ease-out), transform 120ms var(--ease-out);
  }
  .toggle-pw:active { transform: scale(0.96); }
  .check {
    display: flex;
    align-items: center;
    gap: 10px;
    margin-top: 16px;
    padding: 10px 12px;
    border-radius: 8px;
    background: var(--color-paper-2);
    border: 1px solid var(--color-rule);
    font-size: 0.88rem;
    color: var(--color-ink);
    cursor: pointer;
  }
  .check input[type="checkbox"] {
    width: 18px;
    height: 18px;
    margin: 0;
    flex: 0 0 auto;
    cursor: pointer;
  }
  @supports not (accent-color: #bc8a0a) {
    .check { position: relative; padding-left: 38px; }
    .check input[type="checkbox"] {
      position: absolute;
      clip-path: inset(50%);
      overflow: hidden;
      width: 1px;
      height: 1px;
    }
    .check span::before {
      content: "";
      position: absolute;
      left: 12px;
      top: 50%;
      transform: translateY(-50%);
      width: 18px;
      height: 18px;
      border: 2px solid var(--color-rule-strong);
      border-radius: 4px;
      background: var(--color-paper);
    }
    .check input[type="checkbox"]:checked + span::before {
      background: var(--color-accent);
      border-color: var(--color-accent);
    }
    .check input[type="checkbox"]:checked + span::after {
      content: "✓";
      position: absolute;
      left: 16px;
      top: 50%;
      transform: translateY(-50%);
      color: var(--color-accent-ink);
      font-size: 12px;
      font-weight: 700;
    }
  }
  .btn {
    width: 100%;
    margin-top: 18px;
    padding: 12px 16px;
    border: 1px solid var(--color-accent);
    border-radius: 9px;
    background: var(--color-accent);
    color: var(--color-accent-ink);
    font: 700 0.98rem/1.2 var(--font-body);
    cursor: pointer;
    transition: background-color 140ms var(--ease-out), transform 120ms var(--ease-out);
  }
  .btn:hover { background: var(--color-accent-hover); }
  .btn:active { transform: scale(0.98); }
  .alert {
    padding: 10px 12px;
    margin-bottom: 14px;
    border-radius: 8px;
    background: var(--color-err-bg);
    border: 1px solid var(--color-err-rule);
    color: var(--color-err);
    font-size: 0.88rem;
  }
  .hidden { display: none; }
  .footer {
    margin-top: 24px;
    text-align: center;
    font-size: 0.78rem;
    color: var(--color-muted);
  }
  @media (prefers-reduced-motion: reduce) {
    .card { animation: none; }
    .pill, input, .toggle-pw, .btn { transition: none; }
  }
]]

local FONTS_LINK = '<link rel="preconnect" href="https://fonts.googleapis.com">'
    .. '<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>'
    .. '<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Instrument+Sans:wght@400;600;700&family=Instrument+Serif&family=JetBrains+Mono:wght@400;600&display=swap">'

local function renderBrandLogoHtml(token, opts)
    opts = opts or {}
    if opts.has_dual_logo and token then
        local t = escapeHtml(token)
        return '<picture>'
            .. '<source srcset="/' .. t .. '/logo-dark.webp" media="(prefers-color-scheme: dark)">'
            .. '<img class="brand-logo" src="/' .. t .. '/logo-light.webp" alt="Tomedown" width="240" height="72">'
            .. '</picture>'
    elseif opts.has_logo and token then
        return '<img class="brand-logo invert-dark" src="/' .. escapeHtml(token) .. '/logo.png" alt="Tomedown" width="204" height="40">'
    end
    return BRAND_LOGO_SVG
end

function M.renderFormHtml(token, opts)
    opts = opts or {}
    local err = opts.error
    local vals = opts.values or {}
    local provider = vals.provider or "koofr"
    local name = vals.name or ""
    local address = vals.address or (provider == "koofr" and "https://app.koofr.net/dav/Koofr" or "")
    local username = vals.username or ""
    local folder = vals.folder or "/Tomedown"
    local enable_upload
    if opts.is_post then
        enable_upload = (vals.enable_upload == "1")
    else
        enable_upload = (vals.enable_upload ~= "0")
    end

    local err_html = ""
    if err and err ~= "" then
        err_html = '<div class="alert" role="alert">' .. escapeHtml(err) .. '</div>'
    end

    local logo_html = renderBrandLogoHtml(token, opts)

    return [[<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Tomedown · Cloud Setup</title>
]] .. FONTS_LINK .. [[
<style>]] .. SHARED_CSS .. [[</style>
</head>
<body>
<main class="wrap">
  <header class="header">
    <h1 class="brand-title">Cloud Setup</h1>
    <p class="brand-sub">Connect your cloud storage directly over local Wi-Fi.</p>
  </header>

  <div class="badge-wrap"><div class="badge"><span class="badge-dot" aria-hidden="true"></span>Local Wi-Fi session · one-time link</div></div>

  <section class="card">
    ]] .. err_html .. [[
    <form id="cloud-form" method="POST" action="/]] .. escapeHtml(token) .. [[">
      <input type="hidden" id="provider" name="provider" value="]] .. escapeHtml(provider) .. [[">
      <div class="pills" role="tablist" aria-label="Cloud provider">
        <button type="button" class="pill" role="tab" aria-selected="false" data-p="koofr">Koofr</button>
        <button type="button" class="pill" role="tab" aria-selected="false" data-p="nextcloud">Nextcloud</button>
        <button type="button" class="pill" role="tab" aria-selected="false" data-p="webdav">WebDAV</button>
        <button type="button" class="pill" role="tab" aria-selected="false" data-p="dropbox">Dropbox</button>
        <button type="button" class="pill" role="tab" aria-selected="false" data-p="ftp">FTP</button>
      </div>

      <div class="field">
        <label class="fld-lbl" for="name">Connection name</label>
        <input id="name" name="name" type="text" value="]] .. escapeHtml(name) .. [[" placeholder="Koofr" autocomplete="off">
      </div>

      <div class="field" id="row-address">
        <label class="fld-lbl" for="address" id="lbl-address">Server URL</label>
        <p class="hint" id="hint-address"></p>
        <input id="address" name="address" class="mono" type="url" value="]] .. escapeHtml(address) .. [[" placeholder="https://app.koofr.net/dav/Koofr" autocomplete="url" autocapitalize="none" spellcheck="false" aria-describedby="hint-address">
      </div>

      <div class="field" id="row-user">
        <label class="fld-lbl" for="username">Username / Email</label>
        <input id="username" name="username" type="text" autocomplete="username" autocapitalize="none" spellcheck="false" value="]] .. escapeHtml(username) .. [[">
      </div>

      <div class="field">
        <label class="fld-lbl" for="password" id="lbl-password">App password</label>
        <p class="hint" id="hint-password"></p>
        <div class="pw-wrap">
          <input id="password" name="password" type="password" autocomplete="current-password" value="" aria-describedby="hint-password">
          <button type="button" class="toggle-pw" id="toggle-pw" aria-label="Show password" aria-pressed="false">Show</button>
        </div>
      </div>

      <div class="field">
        <label class="fld-lbl" for="folder">Remote folder</label>
        <p class="hint" id="hint-folder">Folder inside your cloud storage where Tomedown uploads book notes.</p>
        <input id="folder" name="folder" class="mono" type="text" value="]] .. escapeHtml(folder) .. [[" placeholder="/Tomedown" autocapitalize="none" spellcheck="false" aria-describedby="hint-folder">
      </div>

      <label class="check" for="enable_upload">
        <input id="enable_upload" type="checkbox" name="enable_upload" value="1"]] .. (enable_upload and " checked" or "") .. [[>
        <span>Enable automatic cloud upload in Tomedown</span>
      </label>

      <button class="btn" type="submit" id="submit-btn">Save to e-reader</button>
    </form>
  </section>

  <footer class="footer">
    ]] .. logo_html .. [[
    <div>by Manuel B. · Sent directly over local Wi-Fi</div>
  </footer>
</main>
<script>
(function(){
  var presets = {
    koofr: {
      name: "Koofr",
      addr: "https://app.koofr.net/dav/Koofr",
      addrHint: "Pre-filled for Koofr WebDAV.",
      passLabel: "Koofr App Password",
      passHint: 'Generate one in <a href="https://app.koofr.net/app/admin/preferences/password" target="_blank" rel="noopener">Koofr → Preferences → Password</a>.',
      showAddr: true, showUser: true, reqAddr: true, reqUser: true, reqPass: true
    },
    nextcloud: {
      name: "Nextcloud",
      addr: "",
      addrPlaceholder: "https://cloud.example.com/remote.php/dav/files/USER/",
      addrHint: "Copy the WebDAV URL from Nextcloud → Files → Settings (bottom-left).",
      passLabel: "App Password",
      passHint: "Create an app password in Nextcloud → Personal Settings → Security.",
      showAddr: true, showUser: true, reqAddr: true, reqUser: true, reqPass: true
    },
    webdav: {
      name: "WebDAV",
      addr: "",
      addrPlaceholder: "https://dav.example.com/",
      addrHint: "Full WebDAV endpoint URL starting with https:// or http://.",
      passLabel: "Password",
      passHint: "",
      showAddr: true, showUser: true, reqAddr: true, reqUser: true, reqPass: true
    },
    dropbox: {
      name: "Dropbox",
      addr: "",
      addrHint: "",
      passLabel: "Dropbox Access Token",
      passHint: 'Paste your token from <a href="https://www.dropbox.com/developers/apps" target="_blank" rel="noopener">Dropbox App Console</a>.',
      showAddr: false, showUser: false, reqAddr: false, reqUser: false, reqPass: true
    },
    ftp: {
      name: "FTP",
      addr: "",
      addrPlaceholder: "ftp://192.168.1.10:21",
      addrHint: "FTP host or full ftp:// URL.",
      passLabel: "Password",
      passHint: "Leave empty if your FTP server allows anonymous login.",
      showAddr: true, showUser: true, reqAddr: true, reqUser: false, reqPass: false
    }
  };
  var pIn = document.getElementById("provider");
  var nameIn = document.getElementById("name");
  var addrIn = document.getElementById("address");
  var userIn = document.getElementById("username");
  var passIn = document.getElementById("password");
  var rowAddr = document.getElementById("row-address");
  var rowUser = document.getElementById("row-user");
  var hintAddr = document.getElementById("hint-address");
  var lblPass = document.getElementById("lbl-password");
  var hintPass = document.getElementById("hint-password");
  var togglePw = document.getElementById("toggle-pw");
  var form = document.getElementById("cloud-form");
  var submitBtn = document.getElementById("submit-btn");
  var pills = document.querySelectorAll(".pill");

  function apply(p, userClicked) {
    var cfg = presets[p] || presets.koofr;
    pIn.value = p;
    pills.forEach(function(b){
      var on = b.dataset.p === p;
      b.setAttribute("aria-selected", on ? "true" : "false");
    });
    rowAddr.classList.toggle("hidden", !cfg.showAddr);
    rowUser.classList.toggle("hidden", !cfg.showUser);
    addrIn.required = !!cfg.reqAddr;
    userIn.required = !!cfg.reqUser;
    passIn.required = !!cfg.reqPass;
    addrIn.type = (p === "ftp") ? "text" : "url";
    if (cfg.addrPlaceholder) addrIn.placeholder = cfg.addrPlaceholder;
    if (userClicked) {
      if (cfg.addr) addrIn.value = cfg.addr;
      else if (addrIn.value === "https://app.koofr.net/dav/Koofr") addrIn.value = "";
    }
    nameIn.placeholder = cfg.name;
    hintAddr.innerHTML = cfg.addrHint || "";
    lblPass.textContent = cfg.passLabel;
    hintPass.innerHTML = cfg.passHint || "";
  }
  pills.forEach(function(b){
    b.addEventListener("click", function(){ apply(b.dataset.p, true); });
  });
  togglePw.addEventListener("click", function(){
    var shown = passIn.type === "text";
    passIn.type = shown ? "password" : "text";
    togglePw.textContent = shown ? "Show" : "Hide";
    togglePw.setAttribute("aria-pressed", shown ? "false" : "true");
    togglePw.setAttribute("aria-label", shown ? "Show password" : "Hide password");
  });
  if (!CSS.supports || !CSS.supports("selector(:user-invalid)")) {
    form.addEventListener("blur", function(e){
      if (e.target && e.target.checkValidity) {
        e.target.classList.toggle("user-invalid-fallback", !e.target.validity.valid);
      }
    }, true);
    form.addEventListener("invalid", function(e){
      if (e.target) e.target.classList.add("user-invalid-fallback");
    }, true);
  }
  form.addEventListener("submit", function(){
    submitBtn.disabled = true;
    submitBtn.textContent = "Saving…";
  });
  apply(pIn.value || "koofr", false);
})();
</script>
</body>
</html>]]
end

function M.renderSuccessHtml(server_name, folder, opts)
    opts = opts or {}
    local logo_html = renderBrandLogoHtml(opts.token, opts)
    return [[<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Tomedown · Connected</title>
]] .. FONTS_LINK .. [[
<style>]] .. SHARED_CSS .. [[
  .ok-card { text-align: center; padding: 28px 22px; }
  .ok-icon {
    width: 48px; height: 48px; margin: 0 auto 14px;
    border-radius: 50%;
    background: var(--color-ok-bg);
    border: 1px solid var(--color-ok-rule);
    color: var(--color-ok);
    display: grid; place-items: center;
    font-size: 1.4rem; font-weight: 700;
  }
  .ok-title {
    margin: 0 0 8px;
    font: 400 1.55rem/1.2 var(--font-display);
    color: var(--color-ink);
  }
  .ok-text { color: var(--color-ink-2); margin: 6px 0; font-size: 0.95rem; }
  .ok-code {
    display: inline-block;
    padding: 2px 7px;
    border-radius: 6px;
    background: var(--color-paper-2);
    border: 1px solid var(--color-rule);
    font: 600 0.88rem/1.3 var(--font-mono);
    color: var(--color-ink);
  }
  .ok-note { color: var(--color-muted); font-size: 0.85rem; margin-top: 14px; }
</style>
</head>
<body>
<main class="wrap">
  <header class="header">
    <h1 class="brand-title">Cloud Setup</h1>
  </header>
  <section class="card ok-card">
    <div class="ok-icon" aria-hidden="true">✓</div>
    <h2 class="ok-title">Saved to e-reader</h2>
    <p class="ok-text">Destination <span class="ok-code">]] .. escapeHtml(server_name) .. [[</span>]]
    .. (folder and folder ~= "" and (' → <span class="ok-code">' .. escapeHtml(folder) .. '</span>') or "")
    .. [[ is ready in Tomedown.</p>
    <p class="ok-note">You can close this tab and return to your e-reader.</p>
  </section>
  <footer class="footer">
    ]] .. logo_html .. [[
    <div>by Manuel B.</div>
  </footer>
</main>
</body>
</html>]]
end

-- ---------------------------------------------------------------------------
-- Runtime session (KOReader UI + LuaSocket)
-- ---------------------------------------------------------------------------

local function getLocalIp()
    local ok, socket = pcall(require, "socket")
    if not ok or not socket then
        return nil
    end
    local udp = socket.udp()
    if not udp then
        return nil
    end
    -- Setting peer on a UDP socket does not transmit any packet; it lets the OS
    -- pick the active Wi-Fi interface IP.
    udp:setpeername("192.0.2.1", 80)
    local ip = udp:getsockname()
    udp:close()
    if type(ip) == "string" and ip ~= "" and ip ~= "0.0.0.0" then
        return ip
    end
    return nil
end

local function httpResponse(status, content_type, body, cache_control)
    return table.concat({
        "HTTP/1.1 " .. status,
        "Content-Type: " .. content_type,
        "Content-Length: " .. tostring(#body),
        "Connection: close",
        "Cache-Control: " .. (cache_control or "no-store"),
        "",
        body,
    }, "\r\n")
end

local function sendAll(client, data)
    local total = #data
    local sent = 0
    while sent < total do
        local idx, err, partial = client:send(data, sent + 1, total)
        if idx then
            sent = idx
        elseif partial and partial > sent then
            sent = partial
        else
            return nil, err
        end
    end
    return true
end

local function readHttpRequestFromClient(client)
    client:settimeout(0.5)
    local lines = {}
    local content_length = 0
    local expect_continue = false
    local header_count = 0
    while header_count < 64 do
        local line, err = client:receive("*l")
        if not line then
            if #lines == 0 then
                return nil, err
            end
            break
        end
        lines[#lines + 1] = line
        header_count = header_count + 1
        if line == "" then
            break
        end
        local low = line:lower()
        local cl = low:match("^content%-length:%s*(%d+)")
        if cl then
            content_length = tonumber(cl) or 0
        elseif low:match("^expect:%s*100%-continue") then
            expect_continue = true
        end
    end
    if content_length > 65536 then
        return nil, "payload_too_large"
    end
    if expect_continue then
        sendAll(client, "HTTP/1.1 100 Continue\r\n\r\n")
    end
    local body = ""
    if content_length > 0 then
        client:settimeout(2)
        local chunks = {}
        local got = 0
        while got < content_length do
            local chunk, err, partial = client:receive(content_length - got)
            local data = chunk or partial
            if data and #data > 0 then
                chunks[#chunks + 1] = data
                got = got + #data
            end
            if not chunk then
                break
            end
        end
        body = table.concat(chunks)
    end
    return table.concat(lines, "\r\n") .. "\r\n" .. body
end

local function loadPluginAsset(plugin, rel_path)
    local candidates = {}
    if type(plugin) == "table" and type(plugin.path) == "string" and plugin.path ~= "" then
        candidates[#candidates + 1] = plugin.path .. "/" .. rel_path
    end
    local info = debug and debug.getinfo and debug.getinfo(1, "S")
    if info and type(info.source) == "string" and info.source:sub(1, 1) == "@" then
        local dir = info.source:sub(2):match("^(.*)/[^/]+$")
        if dir then
            candidates[#candidates + 1] = dir .. "/" .. rel_path
        end
    end
    for __, p in ipairs(candidates) do
        local f = io.open(p, "rb")
        if f then
            local data = f:read("*a")
            f:close()
            if data and #data > 0 then
                return data
            end
        end
    end
    return nil
end

local function saveServerToKOReader(server, remote_folder, enable_upload)
    local DataStorage = require("datastorage")
    local LuaSettings = require("luasettings")
    local cs_path = DataStorage:getSettingsDir() .. "/cloudstorage.lua"
    local cs_settings = LuaSettings:open(cs_path)
    local cs_servers = cs_settings:readSetting("cs_servers") or {}
    M.upsertCloudServer(cs_servers, server)
    cs_settings:saveSetting("cs_servers", cs_servers)
    cs_settings:flush()

    shared.setSetting("server", server)
    shared.setSetting("remote_folder", remote_folder or "")
    if enable_upload then
        shared.setSetting("upload", true)
    end
end

local active_stop_fn = nil

function M.startSession(plugin, touchmenu)
    local NetworkMgr = require("ui/network/manager")
    local UIManager = require("ui/uimanager")
    local InfoMessage = require("ui/widget/infomessage")

    if active_stop_fn then
        active_stop_fn()
    end

    NetworkMgr:runWhenConnected(function()
        local ok_sock, socket = pcall(require, "socket")
        if not ok_sock or not socket then
            UIManager:show(InfoMessage:new{
                text = _("LuaSocket is unavailable on this device."),
            })
            return
        end

        local ip = getLocalIp()
        if not ip then
            UIManager:show(InfoMessage:new{
                text = _("Could not detect the Wi-Fi IP address. Please check your Wi-Fi connection."),
            })
            return
        end

        local srv, bind_err = socket.bind("*", M.PREFERRED_PORT)
        if not srv then
            srv, bind_err = socket.bind("*", 0)
        end
        if not srv then
            UIManager:show(InfoMessage:new{
                text = _("Could not start local pairing server: ") .. tostring(bind_err),
            })
            return
        end
        local __, port = srv:getsockname()
        srv:settimeout(0)

        local token = M.generateToken()
        local url = "http://" .. ip .. ":" .. tostring(port) .. "/" .. token
        local logo_light_webp = loadPluginAsset(plugin, "assets/qr-logo-light.webp")
        local logo_dark_webp = loadPluginAsset(plugin, "assets/qr-logo-dark.webp")
        local logo_png = (not (logo_light_webp and logo_dark_webp)) and loadPluginAsset(plugin, "assets/logo.png") or nil
        local has_dual_logo = (logo_light_webp ~= nil and logo_dark_webp ~= nil)
        local has_logo = logo_png ~= nil
        local prefill = M.prefillFromServer(
            plugin and plugin.getServer and plugin:getServer() or nil,
            plugin and plugin.getRemoteFolder and plugin:getRemoteFolder() or ""
        )

        local Blitbuffer = require("ffi/blitbuffer")
        local ButtonTable = require("ui/widget/buttontable")
        local CenterContainer = require("ui/widget/container/centercontainer")
        local Device = require("device")
        local Font = require("ui/font")
        local FrameContainer = require("ui/widget/container/framecontainer")
        local InputContainer = require("ui/widget/container/inputcontainer")
        local QRWidget = require("ui/widget/qrwidget")
        local Size = require("ui/size")
        local TextBoxWidget = require("ui/widget/textboxwidget")
        local VerticalGroup = require("ui/widget/verticalgroup")
        local VerticalSpan = require("ui/widget/verticalspan")
        local Screen = Device.screen
        local T = require("ffi/util").template

        local closed = false
        local poll_fn
        local dialog
        local started_at = os.time()

        local function stopServer()
            if closed then return end
            closed = true
            if active_stop_fn == stopServer then
                active_stop_fn = nil
            end
            if poll_fn then
                UIManager:unschedule(poll_fn)
                poll_fn = nil
            end
            pcall(function() srv:close() end)
            if dialog then
                local d = dialog
                dialog = nil
                UIManager:close(d)
            end
        end
        active_stop_fn = stopServer

        local qr_size = math.min(Screen:scaleBySize(340), math.floor(Screen:getWidth() * 0.55))
        local box_w = math.min(Screen:scaleBySize(480), math.floor(Screen:getWidth() * 0.85))
        local pad = Size.padding.large

        local QRDialog = InputContainer:extend{
            modal = true,
        }
        function QRDialog:init()
            if Device:hasKeys() then
                self.key_events.Close = { { Device.input.group.Back } }
            end
        end
        function QRDialog:onClose()
            stopServer()
            return true
        end
        function QRDialog:onCloseWidget()
            if not closed then
                closed = true
                if poll_fn then
                    UIManager:unschedule(poll_fn)
                    poll_fn = nil
                end
                pcall(function() srv:close() end)
            end
        end

        dialog = QRDialog:new{
            dimen = Screen:getSize(),
        }

        local content = VerticalGroup:new{
            align = "center",
            TextBoxWidget:new{
                text = _("Scan with your phone (same Wi-Fi) to configure cloud storage:"),
                face = Font:getFace("cfont", 20),
                width = box_w - 2 * pad,
                alignment = "center",
            },
            VerticalSpan:new{ width = Size.span.vertical_large },
            QRWidget:new{
                text = url,
                width = qr_size,
                height = qr_size,
            },
            VerticalSpan:new{ width = Size.span.vertical_default },
            TextBoxWidget:new{
                text = url,
                face = Font:getFace("infont", 16),
                width = box_w - 2 * pad,
                alignment = "center",
            },
            VerticalSpan:new{ width = Size.span.vertical_large },
            ButtonTable:new{
                width = box_w - 2 * pad,
                show_parent = dialog,
                buttons = {
                    {
                        {
                            text = _("Cancel"),
                            callback = stopServer,
                        },
                    },
                },
            },
        }

        dialog[1] = CenterContainer:new{
            dimen = Screen:getSize(),
            FrameContainer:new{
                background = Blitbuffer.COLOR_WHITE,
                bordersize = Size.border.window,
                radius = Size.radius.window,
                padding = pad,
                content,
            },
        }
        UIManager:show(dialog)

        local expected_path = "/" .. token
        local logo_path = "/" .. token .. "/logo.png"
        local logo_light_path = "/" .. token .. "/logo-light.webp"
        local logo_dark_path = "/" .. token .. "/logo-dark.webp"
        poll_fn = function()
            if closed then return end
            if os.time() - started_at >= M.SESSION_TIMEOUT then
                stopServer()
                UIManager:show(InfoMessage:new{
                    text = _("Cloud QR pairing timed out."),
                })
                return
            end

            for __ = 1, 4 do
                local client = srv:accept()
                if not client then
                    break
                end
                local raw, read_err = readHttpRequestFromClient(client)
                if read_err == "payload_too_large" then
                    sendAll(client, httpResponse("413 Payload Too Large", "text/plain; charset=utf-8", "Payload too large"))
                    client:close()
                else
                local req = raw and M.parseHttpRequest(raw)
                if not req then
                    client:close()
                elseif req.method == "GET" and req.path == logo_light_path and logo_light_webp then
                    sendAll(client, httpResponse("200 OK", "image/webp", logo_light_webp, "private, max-age=300"))
                    client:close()
                elseif req.method == "GET" and req.path == logo_dark_path and logo_dark_webp then
                    sendAll(client, httpResponse("200 OK", "image/webp", logo_dark_webp, "private, max-age=300"))
                    client:close()
                elseif req.method == "GET" and req.path == logo_path and logo_png then
                    sendAll(client, httpResponse("200 OK", "image/png", logo_png, "private, max-age=300"))
                    client:close()
                elseif req.path ~= expected_path then
                    sendAll(client, httpResponse("404 Not Found", "text/plain; charset=utf-8", "Not found"))
                    client:close()
                elseif req.method == "GET" then
                    local html = M.renderFormHtml(token, { values = prefill, has_dual_logo = has_dual_logo, has_logo = has_logo })
                    sendAll(client, httpResponse("200 OK", "text/html; charset=utf-8", html))
                    client:close()
                elseif req.method == "POST" then
                    local fields = M.parseFormBody(req.body)
                    local server, remote_folder, err = M.validateAndBuildServer(fields)
                    if err then
                        local html = M.renderFormHtml(token, { error = err, values = fields, is_post = true, has_dual_logo = has_dual_logo, has_logo = has_logo })
                        sendAll(client, httpResponse("400 Bad Request", "text/html; charset=utf-8", html))
                        client:close()
                    else
                        local enable_upload = (fields.enable_upload == "1")
                        local ok_save, save_err = pcall(saveServerToKOReader, server, remote_folder, enable_upload)
                        if not ok_save then
                            local html = M.renderFormHtml(token, {
                                error = "Could not save settings: " .. tostring(save_err),
                                values = fields,
                                is_post = true,
                                has_dual_logo = has_dual_logo,
                                has_logo = has_logo,
                            })
                            sendAll(client, httpResponse("500 Internal Server Error", "text/html; charset=utf-8", html))
                            client:close()
                        else
                            local html = M.renderSuccessHtml(
                                server.name,
                                remote_folder ~= "" and remote_folder or server.url,
                                { has_dual_logo = has_dual_logo, has_logo = has_logo, token = token }
                            )
                            sendAll(client, httpResponse("200 OK", "text/html; charset=utf-8", html))
                            client:close()
                            stopServer()
                            if touchmenu and touchmenu.updateItems then
                                touchmenu:updateItems()
                            end
                            UIManager:show(InfoMessage:new{
                                text = T(_("Cloud storage configured: %1"), server.name),
                            })
                            return
                        end
                    end
                else
                    sendAll(client, httpResponse("405 Method Not Allowed", "text/plain; charset=utf-8", "Method not allowed"))
                    client:close()
                end
                end
            end

            if not closed then
                UIManager:scheduleIn(M.POLL_INTERVAL, poll_fn)
            end
        end

        UIManager:scheduleIn(M.POLL_INTERVAL, poll_fn)
    end)
end

return M
