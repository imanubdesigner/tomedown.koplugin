local T = require("common")
local qr = require("tomedown_qr_pairing")

-- 1. Token generation
do
    local t1 = qr.generateToken()
    local t2 = qr.generateToken()
    T.check(type(t1) == "string" and #t1 == 16 and t1:match("^%x+$") ~= nil,
        "generateToken returns 16-char hex token")
    T.check(t1 ~= t2, "consecutive tokens differ")
end

-- 2. URL decoding and form body parsing
do
    T.check(qr.urlDecode("hello+world%21%20%2Ftest") == "hello world! /test",
        "urlDecode decodes + and %XX escapes")
    local form = qr.parseFormBody("provider=koofr&username=user%40example.com&password=p%40ss%2B1&folder=%2FTomedown%2FNotes&enable_upload=1")
    T.check(form.provider == "koofr"
            and form.username == "user@example.com"
            and form.password == "p@ss+1"
            and form.folder == "/Tomedown/Notes"
            and form.enable_upload == "1",
        "parseFormBody decodes application/x-www-form-urlencoded fields")
end

-- 3. HTTP request parser
do
    local raw = "POST /abc123def4567890?x=1 HTTP/1.1\r\nHost: 192.168.1.5:5000\r\nContent-Length: 14\r\n\r\nprovider=koofr"
    local req = qr.parseHttpRequest(raw)
    T.check(req ~= nil and req.method == "POST" and req.path == "/abc123def4567890"
            and req.headers["content-length"] == "14" and req.body == "provider=koofr",
        "parseHttpRequest extracts method, path without query, headers, and body")
    T.check(qr.parseHttpRequest("") == nil, "parseHttpRequest rejects empty input")
end

-- 4. Validation & server building for all 5 presets
do
    -- Koofr preset
    local srv, folder, err = qr.validateAndBuildServer({
        provider = "koofr",
        username = "alice@example.com",
        password = "app-password-123",
        folder = "Books/Tomedown/",
    })
    T.check(err == nil and srv.type == "webdav" and srv.name == "Koofr"
            and srv.address == "https://app.koofr.net/dav/Koofr"
            and srv.username == "alice@example.com"
            and srv.password == "app-password-123"
            and srv.url == "/Books/Tomedown" and folder == "/Books/Tomedown",
        "Koofr preset builds native webdav server with default Koofr URL and normalized folder")

    -- Nextcloud preset
    local nc, nc_folder, nc_err = qr.validateAndBuildServer({
        provider = "nextcloud",
        name = "My Nextcloud",
        address = "https://cloud.example.org/remote.php/dav/files/bob/",
        username = "bob",
        password = "secret",
        folder = "/",
    })
    T.check(nc_err == nil and nc.type == "webdav" and nc.name == "My Nextcloud"
            and nc.url == "/" and nc_folder == "",
        "Nextcloud preset builds webdav server and leaves remote_folder empty for root")

    -- WebDAV invalid URL rejected
    local bad, _, bad_err = qr.validateAndBuildServer({
        provider = "webdav",
        address = "not-a-url",
        username = "bob",
        password = "secret",
    })
    T.check(bad == nil and bad_err ~= nil, "WebDAV rejects URL without http(s)://")

    -- Dropbox preset (folder and root)
    local dbx, dbx_folder, dbx_err = qr.validateAndBuildServer({
        provider = "dropbox",
        password = "sl.token123",
        folder = "/Tomedown",
    })
    T.check(dbx_err == nil and dbx.type == "dropbox" and dbx.name == "Dropbox"
            and dbx.password == "sl.token123" and dbx_folder == "/Tomedown",
        "Dropbox preset builds native dropbox server with token")

    local dbx_root, dbx_root_folder, dbx_root_err = qr.validateAndBuildServer({
        provider = "dropbox",
        password = "sl.token123",
        folder = "/",
    })
    T.check(dbx_root_err == nil and dbx_root.url == "" and dbx_root_folder == "",
        "Dropbox root maps to empty string for Dropbox API v2")

    -- Nextcloud trailing slash stripped from address
    T.check(nc.address == "https://cloud.example.org/remote.php/dav/files/bob",
        "WebDAV address trims trailing slashes")

    -- Prefill from existing server never leaks password
    local pf = qr.prefillFromServer({
        name = "My Koofr",
        type = "webdav",
        address = "https://app.koofr.net/dav/Koofr",
        username = "alice@example.com",
        password = "super-secret-password",
        url = "/Notes",
    }, "/Notes/Books")
    T.check(pf.provider == "koofr" and pf.username == "alice@example.com"
            and pf.folder == "/Notes/Books" and pf.password == nil,
        "prefillFromServer infers Koofr preset and never exposes stored password")

    -- FTP preset adds ftp:// scheme when omitted
    local ftp, _, ftp_err = qr.validateAndBuildServer({
        provider = "ftp",
        address = "192.168.1.20:21",
        username = "reader",
        password = "pw",
        folder = "/notes",
    })
    T.check(ftp_err == nil and ftp.type == "ftp" and ftp.address == "ftp://192.168.1.20:21"
            and ftp.url == "/notes",
        "FTP preset normalizes missing ftp:// prefix")
end

-- 5. Upsert into cs_servers
do
    local servers = {
        { name = "Koofr", type = "webdav", address = "old", password = "old" },
        { name = "Dropbox", type = "dropbox", password = "tok" },
    }
    qr.upsertCloudServer(servers, { name = "Koofr", type = "webdav", address = "new", password = "new" })
    T.check(#servers == 2 and servers[1].address == "new",
        "upsertCloudServer updates existing server with same name and type")
    qr.upsertCloudServer(servers, { name = "Nextcloud", type = "webdav", address = "https://nc", password = "pw" })
    T.check(#servers == 3 and servers[3].name == "Nextcloud",
        "upsertCloudServer appends new server")
end

-- 6. HTML rendering & XSS escaping
do
    local html = qr.renderFormHtml("deadbeef12345678", {
        error = "<script>alert(1)</script>",
        values = { provider = "nextcloud", username = 'a"b' },
    })
    T.check(T.contains(html, 'action="/deadbeef12345678"')
            and T.contains(html, "&lt;script&gt;alert(1)&lt;/script&gt;")
            and not T.contains(html, "<script>alert(1)</script>")
            and T.contains(html, 'value="a&quot;b"'),
        "renderFormHtml escapes error and values and includes token action")

    -- Control characters / newlines pasted from mobile clipboard are stripped
    local clean_dbx, _, clean_err = qr.validateAndBuildServer({
        provider = "dropbox",
        password = "  sl.tok\r\nen123\n ",
        folder = "/Tomedown\r\n",
    })
    T.check(clean_err == nil and clean_dbx.password == "sl.token123" and clean_dbx.url == "/Tomedown",
        "validateAndBuildServer strips CR/LF control chars from pasted tokens and folders")

    local html_unchecked = qr.renderFormHtml("deadbeef12345678", {
        error = "Missing password",
        is_post = true,
        values = { provider = "koofr", username = "alice@example.com" },
    })
    T.check(not T.contains(html_unchecked, 'name="enable_upload" value="1" checked'),
        "renderFormHtml preserves unchecked enable_upload after POST validation error")

    local ok_html = qr.renderSuccessHtml("Koofr <1>", "/Tomedown")
    T.check(T.contains(ok_html, "Koofr &lt;1&gt;") and T.contains(ok_html, "/Tomedown"),
        "renderSuccessHtml escapes server name and displays folder")
    T.check(not T.contains(html, "fonts.googleapis.com")
            and not T.contains(html, "fonts.gstatic.com"),
        "renderFormHtml does not load Google Fonts")
    T.check(not T.contains(ok_html, "fonts.googleapis.com")
            and not T.contains(ok_html, "fonts.gstatic.com"),
        "renderSuccessHtml does not load Google Fonts")
end

T.finish("test_qr_pairing")
