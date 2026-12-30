/**
 * 哔咔漫画（PicACG）· 官方 API
 *
 * 从哔咔漫画 2.6.82 APK 提取并实测的请求头：app-version 2.3.1.20241111、
 * app-build-version 20250144，nonce/app-uuid 随机，签名算法沿用原源。
 * 支持官方 APK 定义的 7 条 API 线路，并在请求失败时自动切换线路重试。
 * 正常请求沿用最近成功的线路；只有失败才尝试下一条，不会并发请求全部线路。
 * 图片在官方直连、中转直连和图片镜像之间按失败自动切换；
 * 章节图片再按 original → high → medium → low 自动降档。
 * 正式版：由实测通过的试验源发布。
 */

class Picacomic extends ComicSource {
    // 单文件源：只为明确的题材标签补同义写法，交给 Venera 的标签屏蔽规则。
    static filterTags(tags) {
        const genre = /^(?:bl|ｂｌ|bl向|bl漫[画畫]|男同|男同性[恋戀]|耽美(?:花[園园])?|yaoi|boys?['’]?\s*love)$/i
        if (!tags.some(t => typeof t === "string" && genre.test(t.trim()))) return tags
        const names = ["BL", "男同", "耽美", "Yaoi", "Boys' Love", "Boys’ Love"]
        const seen = new Set(tags.map(t => String(t).toLowerCase()))
        return tags.concat(names.filter(t => !seen.has(t.toLowerCase())))
    }

    // 保留站点原有分组和跳转参数，不把作者名或状态当题材。
    static detailTags(groups, ...keys) {
        const tags = keys.flatMap(key => groups[key] || [])
        const extra = this.filterTags(tags).slice(tags.length)
        return extra.length ? { ...groups, "同义标签": extra } : groups
    }

    name = "哔咔漫画"

    key = "picacomic"

    version = "1.3.2"

    minAppVersion = "1.6.0"

    url = "https://picacomic.com"

    /// 官方 APK RouteTarget 的 7 条 API 线路；分流域名只用于 API，不改写图片域名。
    static apiRoutes = [
        { id: "official", label: "官方线路", domain: "picacomic.com", baseUrl: "https://picaapi.picacomic.com" },
        { id: "proxy1", label: "分流1", domain: "go2778.com", baseUrl: "https://picaapi.go2778.com" },
        { id: "proxy2", label: "分流2", domain: "part26.art", baseUrl: "https://picaapi.part26.art" },
        { id: "proxy3", label: "分流3", domain: "part26.click", baseUrl: "https://picaapi.part26.click" },
        { id: "proxy4", label: "分流4", domain: "part26.help", baseUrl: "https://picaapi.part26.help" },
        { id: "proxy5", label: "分流5", domain: "part26.sbs", baseUrl: "https://picaapi.part26.sbs" },
        { id: "proxy6", label: "分流6", domain: "part26.top", baseUrl: "https://picaapi.part26.top" },
    ]

    /// 自动模式的初始顺序：优先沿用原源常用的 go2778，再尝试其它分流，官方兜底。
    static autoRouteOrder = ["proxy1", "proxy2", "proxy3", "proxy4", "proxy5", "proxy6", "official"]

    /// 单条线路的等待上限；超时只影响这条线路，随后自动换下一条。
    static requestTimeoutMs = 10000

    static loginTimeoutMs = 15000

    /// 画质优先级：官方原图优先，缺失或取图失败时逐档降级。
    static qualityOrder = ["original", "high", "medium", "low"]

    static apiKey = "C69BAF41DA5ABD1FFEDC6D2FEA56B"

    static appVersion = "2.3.1.20241111"

    static appBuildVersion = "20250144"

    // 与 Mihon 扩展里 encrypt() 的 hmac 键逐字节一致（里面有反斜杠、引号、反引号）
    static signKey = "~d}$Q7$eIni=V)9\\RK/P.RM4;9[7|@/CA}b~OW!3?EV`:<>M7pddUBL5n|0/*Cn"

    /// 排序：新到旧 / 旧到新 / 最多爱心 / 最多浏览
    static sortOptions = [
        ["dd", "新到旧"],
        ["da", "旧到新"],
        ["ld", "最多爱心"],
        ["vd", "最多浏览"],
    ]

    /// 榜单（comics/leaderboard 的 tt 参数）
    static rankOptions = [
        ["H24", "日榜"],
        ["D7", "周榜"],
        ["D30", "月榜"],
    ]

    // 仅收录官方 /categories 返回的漫画频道，不包含网页入口。
    static categories = ["大家都在看", "那年今天", "嗶咔漢化", "全彩", "長篇", "同人", "短篇", "圓神領域", "碧藍幻想", "CG雜圖", "英語 ENG", "生肉", "純愛", "百合花園", "耽美花園", "偽娘哲學", "後宮閃光", "扶他樂園", "單行本", "姐姐系", "妹妹系", "SM", "性轉換", "足の恋", "人妻", "NTR", "強暴", "非人類", "艦隊收藏", "Love Live", "SAO 刀劍神域", "Fate", "東方", "WEBTOON", "禁書目錄", "歐美", "Cosplay", "重口地帶"]
    static topics = Picacomic.categories.filter(c => !["大家都在看", "那年今天"].includes(c))
    static searchCategories(raw) {
        let values
        try { values = Array.isArray(raw) ? raw : JSON.parse(raw || "[]") } catch (_) { return [] }
        return Array.isArray(values) ? [...new Set(values.filter(k => Picacomic.topics.includes(k)))] : []
    }

    validAccount(account) {
        return Array.isArray(account) && account.length === 2 &&
            typeof account[0] === "string" && typeof account[1] === "string"
    }

    get token() { return String(this.loadData("token") || "") }

    activeLogins = 0
    tokenRefresh = null
    activeRouteId = null
    pageCache = new Map()

    static routeById(id) {
        return Picacomic.apiRoutes.find(route => route.id === id) || null
    }

    static routeError(message, retryable) {
        const error = new Error(message)
        error.retryable = retryable
        return error
    }

    /// 新字段与旧版字段隔离；旧版选择不会把新版锁死在单条线路上。
    get routePreference() {
        const saved = String(this.loadData("pica_route_mode") || "auto")
        return saved === "auto" || Picacomic.routeById(saved) ? saved : "auto"
    }

    /// 首选线路排第一，其次是最近成功的线路，再按自动顺序补齐其余线路。
    orderedRoutes() {
        const preference = this.routePreference
        const firstId = preference === "auto"
            ? (this.activeRouteId || Picacomic.autoRouteOrder[0])
            : preference
        const ordered = []
        const add = id => {
            const route = Picacomic.routeById(id)
            if (route && !ordered.some(item => item.id === route.id)) ordered.push(route)
        }
        add(firstId)
        if (this.activeRouteId) add(this.activeRouteId)
        for (const id of Picacomic.autoRouteOrder) add(id)
        for (const route of Picacomic.apiRoutes) add(route.id)
        return ordered
    }

    noteRouteSuccess(route) {
        if (this.activeRouteId && this.activeRouteId !== route.id) {
            console.log(`Picacomic API route: ${this.activeRouteId} -> ${route.id}`)
        }
        this.activeRouteId = route.id
    }

    async withTimeout(task, ms, label) {
        // VeneraX 的移动端 init.js 用 delay Future 模拟 setTimeout，返回 undefined，
        // 且没有 clearTimeout。此时无需清理定时器；Promise.race 已结束后，迟到的
        // reject 不会影响结果。桌面测试环境若提供 clearTimeout，则照常清理。
        if (typeof setTimeout !== "function") return await Promise.resolve(task)
        let timer = null
        try {
            return await Promise.race([
                Promise.resolve(task),
                new Promise((_, reject) => {
                    timer = setTimeout(() => reject(new Error(`${label} 请求超时（${ms} ms）`)), ms)
                }),
            ])
        } finally {
            if (timer != null && typeof clearTimeout === "function") clearTimeout(timer)
        }
    }

    /// 官方客户端 nonce 使用 32 位十六进制字符；uuid 使用 32 位十六进制。
    static randomString(length) {
        const chars = "0123456789abcdef"
        let out = ""
        for (let i = 0; i < length; i++) {
            out += chars.charAt(randomInt(0, chars.length - 1))
        }
        return out
    }

    /// 生成一次请求所需的全部头（含签名与 token）
    buildHeaders(path, method, includeAuth = true, quality = "medium") {
        let time = String(Math.floor(Date.now() / 1000))
        let nonce = Picacomic.randomString(32)
        // 签名用的是「相对路径 + query」，不带开头的斜杠（带斜杠会被判签名错误，
        // 服务端只回一个空的 success）。
        let signedPath = path.startsWith("/") ? path.substring(1) : path
        let raw = (signedPath + time + nonce + method + Picacomic.apiKey).toLowerCase()
        let signature = Convert.hmacString(
            Convert.encodeUtf8(Picacomic.signKey),
            Convert.encodeUtf8(raw),
            "sha256"
        )
        let headers = {
            "api-key": Picacomic.apiKey,
            "app-channel": "1",
            "app-version": Picacomic.appVersion,
            "app-uuid": Picacomic.randomString(32),
            "app-platform": "android",
            "app-build-version": Picacomic.appBuildVersion,
            "user-agent": "okhttp/3.8.1",
            "accept": "application/vnd.picacomic.com.v1+json",
            "image-quality": quality,
            "content-type": "application/json; charset=UTF-8",
            "time": time,
            "nonce": nonce,
            "signature": signature,
        }
        let token = includeAuth ? this.token : ""
        if (token.length > 0) {
            headers["authorization"] = token
        }
        return headers
    }

    /// 在指定线路上发送一次请求，并把等待限制在 JS 侧（框架没有 timeout 参数）。
    async sendOnRoute(route, path, method = "GET", body = null, quality = "medium", timeoutMs = Picacomic.requestTimeoutMs, includeAuth = true) {
        if (typeof path !== "string" || !path.startsWith("/") || path.startsWith("//")) {
            throw Picacomic.routeError("Invalid Pica API path.", false)
        }
        const url = route.baseUrl + path
        const headers = this.buildHeaders(path, method, includeAuth, quality)
        let pending
        if (method === "POST") {
            pending = Network.post(url, headers, body === null ? "" : body)
        } else {
            pending = Network.get(url, headers)
        }
        return await this.withTimeout(pending, timeoutMs, route.label)
    }

    async loginOnRoute(route, account, password) {
        const path = "/auth/sign-in"
        const res = await this.sendOnRoute(
            route, path, "POST",
            JSON.stringify({ email: account, password: password }),
            "medium", Picacomic.loginTimeoutMs, false
        )
        if (res.status === 400 || res.status === 401 || res.status === 422) {
            throw Picacomic.routeError(`登录失败 (HTTP ${res.status})`, false)
        }
        if (res.status !== 200) {
            throw Picacomic.routeError(`登录失败 (HTTP ${res.status})`, true)
        }
        let json
        try {
            json = JSON.parse(res.body)
        } catch (e) {
            throw Picacomic.routeError("登录响应不是有效 JSON", true)
        }
        const token = (json["data"] || {})["token"]
        if (!token) {
            throw Picacomic.routeError(`登录失败：${json["message"] || "请核对账号和密码。"}`, false)
        }
        return token
    }

    /// 登录：按首选顺序尝试线路；传输失败/超时/服务端异常才换线，账号错误立即返回。
    async login(account, password) {
        this.activeLogins++
        try {
            let lastError = null
            for (const route of this.orderedRoutes()) {
                try {
                    const token = await this.loginOnRoute(route, account, password)
                    // 实测七条线路接受同一账号签发的 token，只需保存一份会话。
                    this.saveData("token", token)
                    this.saveData("account", [account, password])
                    this.noteRouteSuccess(route)
                    return true
                } catch (e) {
                    lastError = e
                    if (e && e.retryable === false) throw e
                    console.log(`Picacomic login: ${route.label} unavailable, trying next route`)
                }
            }
            throw lastError || "登录失败：没有可用的 Pica API 线路。"
        } finally {
            this.activeLogins--
        }
    }

    async ensureToken() {
        if (this.token.length > 0) return
        // Multiple requests can discover an expired session together; share one refresh.
        if (this.tokenRefresh) return this.tokenRefresh
        const saved = this.loadData("account")
        if (!this.validAccount(saved)) {
            throw "哔咔漫画尚未登录，请先在漫画源设置中登录后重试。"
        }
        const login = this.login(saved[0], saved[1])
        this.tokenRefresh = login
        try { await login } finally {
            if (this.tokenRefresh === login) this.tokenRefresh = null
        }
    }

    /// 当前请求的首选线路（自动模式优先最近成功线路，否则从分流1开始）。
    async request(path, method = "GET", body = null, quality = "medium") {
        await this.ensureToken()
        const failures = []
        let lastError = null
        for (const route of this.orderedRoutes()) {
            const tokenAtStart = this.token
            try {
                let res = await this.sendOnRoute(route, path, method, body, quality)
                if (res.status === 401) {
                    // Do not invalidate a newer token refreshed by another request.
                    if (this.token === tokenAtStart) this.deleteData("token")
                    await this.ensureToken()
                    res = await this.sendOnRoute(route, path, method, body, quality)
                    if (res.status === 401) {
                        throw Picacomic.routeError("登录状态失效，请重新登录。", false)
                    }
                }
                if (res.status !== 200) {
                    // 400/422 是请求或参数问题，换线路也不会变好。
                    const fatal = res.status === 400 || res.status === 422
                    throw Picacomic.routeError(`Invalid status code: ${res.status}`, !fatal)
                }
                let json
                try {
                    json = JSON.parse(res.body)
                } catch (e) {
                    throw Picacomic.routeError("接口响应不是有效 JSON", true)
                }
                if (json["code"] !== undefined && json["code"] !== 200) {
                    const code = Number(json["code"])
                    const retryable = code >= 500 || code === 408 || code === 429
                    throw Picacomic.routeError(`哔咔接口错误（${json["code"]}）：${json["message"] || ""}`, retryable)
                }
                this.noteRouteSuccess(route)
                return json["data"] || {}
            } catch (e) {
                lastError = e
                if (e && e.retryable === false) throw e
                failures.push(`${route.label}（${route.domain}）`)
                console.log(`Picacomic API: ${route.label} unavailable, trying next route`)
            }
        }
        const detail = lastError && lastError.message ? lastError.message : String(lastError || "")
        throw Picacomic.routeError(`Pica API 全部线路均不可用：${failures.join("、")}。最后错误：${detail}`, false)
    }

    /// 媒体地址解析（只处理绝对 HTTP(S) 地址；保留编码路径、查询参数和端口）。
    static parseMediaUrl(url) {
        const text = String(url ?? "").trim()
        const m = /^(https?:)?\/\/([^/?#]+)(.*)$/i.exec(text)
        if (!m || m[2].includes("@")) return null
        const hostPort = /^(\[[^\]]+\]|[^:]+)(?::(\d+))?$/.exec(m[2])
        if (!hostPort) return null
        const tail = m[3] || ""
        const cut = tail.search(/[?#]/)
        return {
            scheme: (m[1] || "https:").toLowerCase(),
            host: hostPort[1].toLowerCase(),
            port: hostPort[2] || "",
            tail: tail,
            path: cut < 0 ? tail : tail.slice(0, cut),
            query: cut < 0 ? "" : tail.slice(cut),
        }
    }

    /// 把已知镜像/中转地址还原为官方原始地址，用于生成可切换的线路列表。
    static canonicalMediaUrl(url) {
        const text = String(url ?? "")
        const p = Picacomic.parseMediaUrl(text)
        if (!p) return text
        if (p.scheme !== "https:" || p.port) return text
        if (p.host === "storage1.go2778.com") {
            return "https://storage1.picacomic.com" + p.tail
        }
        if (p.host === "storage-b.go2778.com") {
            return "https://storage-b.picacomic.com" + p.tail
        }
        if (p.host === "storage-b.safedataplj.com" && p.path.startsWith("/static/")) {
            const rest = p.path.startsWith("/static/tobs/")
                ? p.path.slice("/static/".length)
                : "tobs/" + p.path.slice("/static/".length)
            return "https://storage-b.picacomic.com/static/" + rest + p.query
        }
        if (p.host === "img.safedataplj.com") {
            // The image proxy embeds the original URL in base64url before .jpg.
            const encoded = /\/g:ce\/([A-Za-z0-9_-]+?)(?:\.(?:jpe?g|png|webp))?$/i.exec(p.path)
            if (encoded) {
                try {
                    let b64 = encoded[1].replace(/-/g, "+").replace(/_/g, "/")
                    while (b64.length % 4 !== 0) b64 += "="
                    const decoded = Convert.decodeUtf8(Convert.decodeBase64(b64))
                    if (/^https?:\/\//i.test(decoded)) return Picacomic.canonicalMediaUrl(decoded)
                } catch (e) {}
            }
        }
        return text
    }

    /// 单个官方地址的优先顺序。手机无代理实测：
    /// - storage1 旧原图 / storage-b 图片：中转直连；
    /// - storage-b 封面/压缩图：safedataplj 镜像优先；
    /// - storage1 的 /static/m/v1/ 新图床：只能靠 VeneraX 的 DNS 覆盖直连官方。
    static officialMediaRoutes(official) {
        const p = Picacomic.parseMediaUrl(official)
        if (!p || p.scheme !== "https:" || p.port) return [{ url: official, label: "原始地址" }]
        const tail = p.path + p.query
        if (p.host === "storage1.picacomic.com") {
            if (p.path.startsWith("/static/tobeimg/")) {
                const rest = p.path.slice("/static/tobeimg/".length)
                return [
                    { url: "https://img.safedataplj.com/" + rest + p.query, label: "图片镜像" },
                    { url: "https://storage1.go2778.com" + tail, label: "中转直连" },
                    { url: official, label: "官方直连" },
                ]
            }
            if (/^\/static\/m\/v\d+\//i.test(p.path)) {
                return [{ url: official, label: "官方直连（DNS 覆盖）" }]
            }
            if (p.path.startsWith("/static/")) {
                return [
                    { url: "https://storage1.go2778.com" + tail, label: "中转直连" },
                    { url: official, label: "官方直连" },
                ]
            }
        }
        if (p.host === "storage-b.picacomic.com") {
            if (p.path.startsWith("/static/tobeimg/")) {
                const rest = p.path.slice("/static/tobeimg/".length)
                return [
                    { url: "https://img.safedataplj.com/" + rest + p.query, label: "图片镜像" },
                    { url: "https://storage-b.go2778.com" + tail, label: "中转直连" },
                    { url: official, label: "官方直连" },
                ]
            }
            if (p.path.startsWith("/static/tobs/")) {
                const rest = p.path.slice("/static/tobs/".length)
                return [
                    { url: "https://storage-b.safedataplj.com/static/" + rest + p.query, label: "图片镜像" },
                    { url: "https://storage-b.go2778.com" + tail, label: "中转直连" },
                    { url: official, label: "官方直连" },
                ]
            }
            if (p.path.startsWith("/static/")) {
                return [
                    { url: "https://storage-b.safedataplj.com" + tail, label: "图片镜像" },
                    { url: "https://storage-b.go2778.com" + tail, label: "中转直连" },
                    { url: official, label: "官方直连" },
                ]
            }
        }
        return [{ url: official, label: "原始地址" }]
    }

    /// 返回一个地址的全部可切换候选，第一项是正常首选，后面是失败兜底。
    /// 输入可以是官方地址、历史中转地址或 safedataplj 镜像地址。
    static mediaCandidates(url) {
        const raw = String(url ?? "").trim()
        if (!raw) return []
        const text = /^\/\//.test(raw) ? "https:" + raw : raw
        const p = Picacomic.parseMediaUrl(text)
        if (!p || (p.scheme !== "https:" && p.scheme !== "http:")) {
            return [{ url: raw, label: "原始地址" }]
        }
        const out = []
        const seen = {}
        const add = (candidate, label) => {
            if (!candidate || seen[candidate]) return
            seen[candidate] = true
            out.push({ url: candidate, label: label })
        }
        const canonical = Picacomic.canonicalMediaUrl(text)
        // A mapped URL already chosen by an older cache stays first. Otherwise
        // always use the route table instead of blindly trusting the API host.
        if (canonical !== text && (p.host === "img.safedataplj.com" || p.host === "storage-b.safedataplj.com")) {
            add(text, "当前地址")
        }
        for (const route of Picacomic.officialMediaRoutes(canonical)) {
            add(route.url, route.label)
        }
        if (out.length === 0) add(raw, "原始地址")
        return out
    }

    /// 媒体地址规范化：返回首选线路（保留此 API 兼容旧调用）。
    static readableMediaUrl(url) {
        const routes = Picacomic.mediaCandidates(url)
        return routes.length > 0 ? routes[0].url : String(url ?? "")
    }

    /// 将接口返回的媒体主机和路径规范为可读地址。
    /// 绝对地址保留自己的主机（仅映射已知的官方媒体域名）。
    static imageUrl(fileServer, path, preferFastRoute = true) {
        // An absolute media URL is already authoritative (including its host,
        // port, path and signed query). Only map Pica's own media hostname.
        let rest = String(path ?? "").trim()
        if (!rest) return ""
        if (/^https?:\/\/[^/?#\s]+(?:[/?#]|$)/i.test(rest)) return preferFastRoute ? Picacomic.readableMediaUrl(rest) : rest
        if (/^\/\/[^/?#\s]+(?:[/?#]|$)/.test(rest)) {
            const absolute = "https:" + rest
            return preferFastRoute ? Picacomic.readableMediaUrl(absolute) : absolute
        }
        if (/^[a-z][a-z\d+.-]*:/i.test(rest)) return ""
        let base = String(fileServer ?? "").trim()
        if (!base) return ""
        if (base.startsWith("//")) base = "https:" + base
        else if (!/^[a-z][a-z\d+.-]*:\/\//i.test(base)) base = "https://" + base
        if (!/^https?:\/\/[^/?#\s@]+(?:\/[^?#]*)?$/i.test(base)) return ""
        base = base.replace(/\/+$/, "")
        if (/^\/+$/.test(rest)) return ""
        rest = rest.replace(/^\/+/, "")
        const baseHasStatic = /\/static$/i.test(base)
        const pathHasStatic = /^static(?:\/|$)/i.test(rest)
        if (baseHasStatic && pathHasStatic) rest = rest.replace(/^static\/?/i, "")
        if (!rest) return ""
        const official = base + (baseHasStatic || pathHasStatic ? "/" : "/static/") + rest
        return preferFastRoute ? Picacomic.readableMediaUrl(official) : official
    }

    /// 列表项 / 详情项统一转成 App 的 Comic
    static toComic(comic) {
        let thumb = comic["thumb"] || {}
        let cover = Picacomic.imageUrl(thumb["fileServer"], thumb["path"])
        let author = comic["author"]
        if (author === undefined || author === null || author === "") {
            author = comic["chineseTeam"]
        }
        let tags = []
        for (let category of comic["categories"] || []) {
            if (!tags.includes(category)) {
                tags.push(category)
            }
        }
        for (let tag of comic["tags"] || []) {
            if (!tags.includes(tag)) {
                tags.push(tag)
            }
        }
        let pagesCount = comic["pagesCount"]
        let epsCount = comic["epsCount"]
        let hasCounts = typeof pagesCount === "number" && typeof epsCount === "number"
        return {
            id: comic["_id"],
            title: comic["title"],
            subTitle: author || "",
            cover: cover,
            tags: Picacomic.filterTags(tags),
            description: hasCounts ? `${pagesCount} 页 · ${epsCount} 话` : "",
        }
    }

    /// 分页列表（data.comics）
    static parsePagedList(data) {
        let comics = data["comics"] || {}
        let docs = comics["docs"] || []
        return {
            comics: docs.map(Picacomic.toComic),
            maxPage: comics["pages"] || 1,
        }
    }

    /// 搜索接口不返回页数/话数，逐条从详情补齐；失败时保留原条目
    // Fetch remaining metadata pages in a small bounded batch.
    async pagedDocs(first, key, requestPage) {
        const initial = first && first[key]
        if (!initial || !Array.isArray(initial.docs)) throw "Invalid first page: " + key
        const total = initial.pages === undefined || initial.pages === null ? 1 : Number(initial.pages)
        // A new comic may legitimately report zero published chapters.
        if (key === "eps" && total === 0 && initial.docs.length === 0 &&
            (initial.page === undefined || Number(initial.page) === 0 || Number(initial.page) === 1)) return []
        if (!Number.isInteger(total) || total < 1 || total > 200) {
            throw "Invalid or excessive page count: " + key
        }
        const checked = (data, page) => {
            const block = data && data[key]
            if (!block || !Array.isArray(block.docs) ||
                (block.page !== undefined && Number(block.page) !== page) ||
                (block.pages !== undefined && Number(block.pages) !== total) ||
                (total > 1 && block.docs.length === 0)) {
                throw "Incomplete or inconsistent response page: " + key + " " + page
            }
            return block.docs
        }
        const docs = checked(first, 1).slice()
        const parallel = 2
        for (let start = 2; start <= total; start += parallel) {
            const batch = []
            for (let page = start; page <= total && page < start + parallel; page++) {
                const requested = page
                batch.push(Promise.resolve(requestPage(requested)).then(result => checked(result, requested)))
            }
            // Promise.all preserves input order even if a later page finishes
            // first. Any status failure aborts subsequent batches (no fallback).
            for (const rows of await Promise.all(batch)) docs.push(...rows)
        }
        return docs
    }

    static rankPaths = {
        "H24": "/comics/leaderboard?tt=H24&ct=VC",
        "D7": "/comics/leaderboard?tt=D7&ct=VC",
        "D30": "/comics/leaderboard?tt=D30&ct=VC",
    }

    /// 榜单接口返回的 data.comics 是数组（不分页）
    static parseRankList(data) {
        let docs = data["comics"] || []
        return {
            comics: docs.map(Picacomic.toComic),
            maxPage: 1,
        }
    }

    explore = [
        {
            title: "哔咔漫画",
            type: "multiPageComicList",
            optionList: [
                {
                    label: "排序",
                    type: "select",
                    options: Picacomic.sortOptions.map(e => `${e[0]}-${e[1]}`),
                },
                {
                    label: "类型",
                    type: "select",
                    options: ["-全部"].concat(Picacomic.categories.map(e => `${e}-${e}`)),
                },
                {
                    label: "榜单",
                    type: "select",
                    options: ["-不启用"].concat(Picacomic.rankOptions.map(e => `${e[0]}-${e[1]}`)),
                },
                {
                    label: "只看收藏",
                    type: "checkbox",
                    default: false,
                },
                {label:"标签", type:"text", default:""},
                {label:"作者", type:"text", default:""},
                {label:"汉化组", type:"text", default:""},
                {label:"上传者 ID", type:"text", default:""},
            ],
            load: async (page, options, filters) => {
                filters = filters || {}
                options = options || []
                let sort = filters["排序"] ?? options[0] ?? "dd"
                let category = filters["类型"] ?? options[1] ?? ""
                let rank = filters["榜单"] ?? options[2] ?? ""
                let onlyFavourite = (filters["只看收藏"] ?? options[3]) === "true"
                if (onlyFavourite && !rank) {
                    sort = sort === "da" ? "da" : "dd"
                    let data = await this.request(`/users/favourite?page=${page}&s=${sort}`)
                    return Picacomic.parsePagedList(data)
                }
                if (rank && Picacomic.rankPaths[rank]) {
                    let data = await this.request(Picacomic.rankPaths[rank])
                    return Picacomic.parseRankList(data)
                }
                let path = `/comics?page=${page}&s=${sort}`
                if (category && category !== "全部") {
                    path += `&c=${encodeURIComponent(category)}`
                }
                for (const [i, label, key] of [[4,"标签","t"],[5,"作者","a"],[6,"汉化组","ct"],[7,"上传者 ID","ca"]]) {
                    const v = String(filters[label] ?? options[i] ?? "").trim()
                    if (v) path += "&" + key + "=" + encodeURIComponent(v)
                }
                const data = await this.request(path)
                return Picacomic.parsePagedList(data)
            },
        },
    ]

    category = {
        title: "哔咔漫画",
        parts: [
            {
                name: "类型",
                type: "fixed",
                categories: Picacomic.categories,
                categoryParams: Picacomic.categories,
                itemType: "category",
            },
            {
                name: "榜单",
                type: "fixed",
                categories: Picacomic.rankOptions.map(e => e[1]),
                categoryParams: Picacomic.rankOptions.map(e => e[0]),
                itemType: "category",
            },
        ],
    }

    categoryComics = {
        load: async (category, param, options, page) => {
            options = options || []
            if (param && Picacomic.rankPaths[param]) {
                let data = await this.request(Picacomic.rankPaths[param])
                return Picacomic.parseRankList(data)
            }
            let sort = options[0] ?? "dd"
            let path = `/comics?page=${page}&s=${sort}`
            if (param) {
                path += `&c=${encodeURIComponent(param)}`
            }
            let data = await this.request(path)
            return Picacomic.parsePagedList(data)
        },
        optionList: [
            {
                notShowWhen: Picacomic.rankOptions.map(e => e[1]),
                label: "排序",
                type: "select",
                options: Picacomic.sortOptions.map(e => `${e[0]}-${e[1]}`),
            },
        ],
    }

    search = {
        load: async (keyword, options, page, filters = {}) => {
            options = options || []
            const sort = filters?.["排序"] ?? options[0] ?? "dd"
            const categories = Picacomic.searchCategories(filters?.["类型"] ?? options[1])
            let path = `/comics/advanced-search?page=${page}`
            let data = await this.request(
                path,
                "POST",
                JSON.stringify({ keyword, sort, ...(categories.length ? {categories} : {}) })
            )
            return Picacomic.parsePagedList(data)
        },
        optionList: [
            {
                label: "排序",
                type: "select",
                options: Picacomic.sortOptions.map(e => `${e[0]}-${e[1]}`),
            },
            {label:"类型", type:"multi-select", default:[],
                options:Picacomic.topics.map(c => c + "-" + c)},
        ],
    }

    static qualityFromMedia(media, requested = "original") {
        const path = String((media && media["path"]) || "")
        const fit = /rs:fit:(\d+):\d+/i.exec(path)
        if (fit) {
            const width = Number(fit[1])
            if (width >= 1000) return "high"
            if (width >= 800) return "medium"
            return "low"
        }
        if (/\/static\/m\/v\d+\//i.test(path)) return "medium"
        if (/tobeimg\//i.test(path)) {
            return requested === "original" ? "medium" : requested
        }
        return "original"
    }

    static qualityFromUrl(url) {
        const value = String(url || "")
        const fit = /rs:fit:(\d+):\d+/i.exec(value)
        if (fit) {
            const width = Number(fit[1])
            if (width >= 1000) return "high"
            if (width >= 800) return "medium"
            return "low"
        }
        if (/\/static\/m\/v\d+\//i.test(value)) return "medium"
        return "original"
    }

    imageHeaders(quality = "medium") {
        return {
            "user-agent": "okhttp/3.8.1",
            "accept": "image/*,*/*",
            "image-quality": quality,
            // VeneraX consumes this marker (it is not sent to the CDN):
            // use a pooled dart:io connection so this source can honor
            // its explicit DNS overrides without rhttp's extra hops.
            "http_client": "dart:io",
        }
    }

    chapterKey(comicId, epOrder) {
        return `${comicId}:${epOrder}`
    }

    async fetchChapterAtQuality(comicId, epOrder, quality) {
        const path = page => `/comics/${comicId}/order/${epOrder}/pages?page=${page}`
        const first = await this.request(path(1), "GET", null, quality)
        const docs = await this.pagedDocs(first, "pages",
            page => this.request(path(page), "GET", null, quality))
        if (docs.length === 0) throw "这一话没有图片"
        const firstBlock = first["pages"] || {}
        const totalPages = Math.max(1, Number(firstBlock["pages"] || 1))
        const pageSize = totalPages > 1 ? (firstBlock["docs"] || []).length : docs.length
        if (!Number.isInteger(pageSize) || pageSize <= 0) {
            throw "章节图片列表为空"
        }
        const pages = docs.map((item, index) => {
            const media = item["media"] || {}
            // Keep the official URL as the stable page key. The concrete
            // preferred mirror/relay is chosen by pageImageConfig, so retries
            // never confuse a previously rewritten URL with the original page.
            const image = Picacomic.imageUrl(media["fileServer"], media["path"], false)
            if (!image) throw "Invalid media URL in chapter; please retry or check source availability"
            return {
                index: index,
                key: image,
                url: image,
                quality: Picacomic.qualityFromMedia(media, quality),
            }
        })
        return {
            comicId: comicId,
            epOrder: epOrder,
            pageSize: pageSize,
            totalPages: totalPages,
            pages: pages,
            fallbackPages: new Map(),
        }
    }

    async loadBestChapter(comicId, epOrder) {
        let lastError = null
        for (const quality of Picacomic.qualityOrder) {
            try {
                return await this.fetchChapterAtQuality(comicId, epOrder, quality)
            } catch (e) {
                lastError = e
                console.log(`Picacomic chapter ${epOrder}: ${quality} unavailable, trying lower quality`)
            }
        }
        throw lastError || "这一话没有图片"
    }

    /// 为一个页面建立独立的线路游标。每次失败先切换媒体线路；
    /// 所有线路都失败后才进入画质降档，两条恢复链不会互相覆盖状态。
    routeImageConfig(url, quality, onRoutesExhausted, trace = "") {
        const routes = Picacomic.mediaCandidates(url)
        let index = 0
        const build = () => {
            const route = routes[index]
            const config = {
                url: route.url,
                headers: this.imageHeaders(quality),
            }
            const hasNextRoute = index + 1 < routes.length
            if (hasNextRoute || onRoutesExhausted) {
                config.onLoadFailed = async () => {
                    if (hasNextRoute) {
                        index++
                        console.log(`Picacomic media${trace}: ${route.label} unavailable, trying ${routes[index].label}`)
                        return build()
                    }
                    return onRoutesExhausted ? await onRoutesExhausted() : null
                }
            }
            return config
        }
        return build()
    }

    pageImageConfig(chapter, entry) {
        const order = Picacomic.qualityOrder
        const canLowerQuality = order.indexOf(entry.quality) < order.length - 1
        return this.routeImageConfig(
            entry.url,
            entry.quality,
            canLowerQuality ? () => this.fallbackPageImage(chapter, entry) : null,
            ` page ${entry.index + 1}`
        )
    }

    async getFallbackDocs(chapter, quality, pageNo) {
        let byPage = chapter.fallbackPages.get(quality)
        if (!byPage) {
            byPage = new Map()
            chapter.fallbackPages.set(quality, byPage)
        }
        if (byPage.has(pageNo)) return byPage.get(pageNo)
        const path = `/comics/${chapter.comicId}/order/${chapter.epOrder}/pages?page=${pageNo}`
        const data = await this.request(path, "GET", null, quality)
        const block = data["pages"] || {}
        if (!Array.isArray(block["docs"]) || block["docs"].length === 0) {
            throw "该画质没有图片列表"
        }
        byPage.set(pageNo, block["docs"])
        return block["docs"]
    }

    async fallbackPageImage(chapter, entry) {
        const order = Picacomic.qualityOrder
        const current = order.indexOf(entry.quality)
        const pageNo = Math.floor(entry.index / chapter.pageSize) + 1
        const offset = entry.index % chapter.pageSize
        for (let i = current + 1; i < order.length; i++) {
            const quality = order[i]
            try {
                const docs = await this.getFallbackDocs(chapter, quality, pageNo)
                const media = (docs[offset] && docs[offset]["media"]) || {}
                const nextUrl = Picacomic.imageUrl(media["fileServer"], media["path"], false)
                if (!nextUrl || nextUrl === entry.url) continue
                const actual = Picacomic.qualityFromMedia(media, quality)
                // Some comics have no resized derivatives: every request
                // returns the original object. Do not loop on that URL.
                if (order.indexOf(actual) <= current) continue
                entry.url = nextUrl
                entry.quality = actual
                return this.pageImageConfig(chapter, entry)
            } catch (e) {
                console.log(`Picacomic page ${entry.index + 1}: ${quality} unavailable`)
            }
        }
        return null
    }

    comic = {
        loadInfo: async (id) => {
            const detailPath = `/comics/${id}`
            const epsPath = page => `/comics/${id}/eps?page=${page}`
            const [data, epsData] = await Promise.all([
                this.request(detailPath, "GET"),
                this.request(epsPath(1), "GET"),
            ])
            let comic = data["comic"] || {}
            let thumb = comic["thumb"] || {}
            let cover = ""
            cover = Picacomic.imageUrl(thumb["fileServer"], thumb["path"])

            // 章节列表（可能多页）
            const docs = await this.pagedDocs(epsData, "eps",
                page => this.request(epsPath(page), "GET"))

            // 新章节在前
            docs.sort((a, b) => (b["order"] || 0) - (a["order"] || 0))
            let chapters = new Map()
            for (let ep of docs) {
                let name = ep["title"] || `第 ${ep["order"]} 话`
                chapters.set(String(ep["order"]), name)
            }
            let chapterGroups = { "每一话": new Map() }
            for (let [chapterId, chapterName] of chapters) {
                chapterGroups["每一话"].set(chapterId, chapterName)
            }

            let tags = {}
            let categories = comic["categories"] || []
            if (categories.length > 0) {
                tags["类型"] = categories
            }
            let extraTags = comic["tags"] || []
            if (extraTags.length > 0) {
                tags["標籤"] = extraTags
            }
            if (comic["author"]) {
                tags["作者"] = [comic["author"]]
            }
            if (comic["chineseTeam"]) {
                tags["漢化"] = [comic["chineseTeam"]]
            }
            tags["狀態"] = [comic["finished"] ? "已完结" : "连载中"]

            return {
                title: comic["title"],
                cover: cover,
                description: comic["description"] || "",
                tags: Picacomic.detailTags(tags, "类型", "標籤"),
                chapters: chapterGroups,
            }
        },

        loadEp: async (comicId, epOrder) => {
            const chapter = await this.loadBestChapter(comicId, epOrder)
            const key = this.chapterKey(comicId, epOrder)
            // Keep a bounded recent-chapter map for quality headers and fallback.
            if (this.pageCache.has(key)) this.pageCache.delete(key)
            this.pageCache.set(key, chapter)
            while (this.pageCache.size > 24) {
                this.pageCache.delete(this.pageCache.keys().next().value)
            }
            return { images: chapter.pages.map(page => page.key) }
        },

        /// 图片走存储域名，不需要鉴权头，只补一个 UA
        // Thumbnails use the same existing media request configuration as reader images.
        onThumbnailLoad: (imageKey, comicId) => {
            return this.comic.onImageLoad(imageKey, comicId)
        },

        onImageLoad: (imageKey, comicId, ep) => {
            const original = String(imageKey ?? "")
            const url = Picacomic.readableMediaUrl(original)
            if (ep !== undefined && ep !== null && comicId !== undefined && comicId !== null) {
                const chapter = this.pageCache.get(this.chapterKey(comicId, ep))
                if (chapter) {
                    const entry = chapter.pages.find(page =>
                        page.key === original || page.key === url ||
                        page.url === original || page.url === url)
                    if (entry) return this.pageImageConfig(chapter, entry)
                }
                // Old history entries are not in the recent-chapter map; keep
                // their inferred quality instead of forcing a lower version.
                return this.routeImageConfig(original, Picacomic.qualityFromUrl(url))
            }
            // Covers/thumbnails stay on the lightweight medium endpoint.
            return this.routeImageConfig(original, "medium")
        },
    }

    settings = {
        api_route_picker: {
            title: "Pica API 线路（7 条 + 自动重试）",
            type: "callback",
            buttonText: "选择优先线路",
            callback: async () => {
                const ids = ["auto"].concat(Picacomic.apiRoutes.map(route => route.id))
                const options = ["自动选择（推荐）"].concat(
                    Picacomic.apiRoutes.map(route => `${route.label} · ${route.domain}`)
                )
                const current = Math.max(0, ids.indexOf(this.routePreference))
                const picked = await UI.showSelectDialog(
                    "选择优先线路（失败会自动尝试其余线路）",
                    options, current
                )
                if (typeof picked !== "number" || picked < 0 || picked >= ids.length) return
                this.saveData("pica_route_mode", ids[picked])
                this.activeRouteId = null
                UI.showDialog(
                    "Pica API 线路",
                    picked === 0
                        ? "已设为自动选择。正常请求会沿用最近成功的线路，失败时自动换线。"
                        : `已设为优先 ${Picacomic.apiRoutes[picked - 1].label}。若该线路失败，会自动尝试其余线路。`,
                    [{ text: "关闭", style: "text", callback: () => {} }]
                )
            }
        }
    }

    account = {
        login: async (account, pwd) => {
            return await this.login(account, pwd)
        },
        logout: () => {
            this.deleteData("token")
            this.deleteData("account")
        },
        registerWebsite: null,
    }
}
