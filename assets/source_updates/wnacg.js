/**
 * 紳士漫畫 (wnacg) 漫画源。
 *
 * 站点 `www.wnacg.site` 的 TCP/TLS 握手会被按 SNI 重置，但同一主机的 QUIC
 * (HTTP/3/UDP) 不被拦截，所以页面请求带 `allowHttp3Fallback`，由客户端在
 * TCP 失败后自动改用 HTTP/3 重试（见 lib/network/image_http3_fallback.dart）。
 *
 * 图片另走 HTTP/1.1 的 `dart:io` 共享连接池：绅士漫画的图片有可用的
 * `*.wnimg3.cfd` 镜像，TCP 无需 QUIC 回退。正文优先用 img4 镜像，失败时
 * 退回带签名的原始 URL（rhttp + HTTP/3）；缩略图优先用 t4 镜像。
 *
 * 解析规则移植自 MIHON 扩展 `zh.wnacg`（WNACG.kt / Filters.kt，Apache-2.0）。
 */
class WNACG extends ComicSource {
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

    // 只保存正常打开详情时已有的题材。按源隔离，列表读取不联网、不补页。
    get tagIndex() {
        if (this._tagIndex) return this._tagIndex
        const index = new Map()
        try {
            const saved = JSON.parse(this.loadData("_detailTagsV1") || "[]")
            if (Array.isArray(saved)) {
                for (const row of saved.slice(-2048)) {
                    if (!Array.isArray(row)) continue
                    const [key, tags] = row
                    if (typeof key === "string" && Array.isArray(tags) &&
                        tags.every(t => typeof t === "string")) index.set(key, tags)
                }
            }
        } catch (_) { /* 旧数据损坏时，仍可正常使用列表。 */ }
        this._tagIndex = index
        return index
    }

    rememberTags(id, tags) {
        if (id == null || !Array.isArray(tags)) return
        const key = String(id)
        const values = [...new Set(tags.filter(t => typeof t === "string" && t.trim()).map(t => t.trim()))]
        // 缺字段或临时空响应不能冲掉已知标签。
        if (!key || !values.length) return
        const index = this.tagIndex
        const previous = index.get(key)
        if (previous && previous.length === values.length &&
            previous.every((t, i) => t === values[i])) return
        index.delete(key)
        index.set(key, values)
        if (index.size > 2048) index.delete(index.keys().next().value)
        try {
            this.saveData("_detailTagsV1", JSON.stringify([...index]))
        } catch (_) { /* 写入失败时仍保留本次会话的标签。 */ }
    }

    listTags(id, tags = []) {
        const known = this.tagIndex.get(String(id))
        return WNACG.filterTags(known ? [...new Set([...tags, ...known])] : tags)
    }

    name = "紳士漫畫"
    key = "wnacg"
    version = "1.1.7"
    minAppVersion = "1.6.0"
    url = "https://www.wnacg.site"

    static defaultBaseUrl = "https://www.wnacg.site"

    // 分类（值 → 名称），与站点 cate 参数一致
    static categories = [
        ["", "全部"],
        ["5", "同人志"],
        ["12", "　└ 日语"],
        ["16", "　└ English"],
        ["1", "　└ 汉化"],
        ["2", "　└ CG画集"],
        ["6", "单行本"],
        ["13", "　└ 日语"],
        ["17", "　└ English"],
        ["9", "　└ 汉化"],
        ["7", "杂志&短篇"],
        ["14", "　└ 日语"],
        ["18", "　└ English"],
        ["10", "　└ 汉化"],
        ["3", "写真&Cosplay"],
        ["22", "3D&漫画"],
        ["23", "　└ 汉化"],
        ["24", "　└ 其他"],
        ["37", "AI图集"],
    ]

    // Keep the parent in each label: flat chips cannot convey indentation.
    static categoryChoices = (() => {
        let parent = ""
        return WNACG.categories.map(([id, name]) => {
            if (!name.includes("└")) {
                parent = name === "杂志&短篇" ? "杂志" : name === "3D&漫画" ? "3D" : name
                return [id, name]
            }
            const lang = name.split("└")[1].trim().replace("English", "英语")
            return [id, parent + "·" + lang]
        })
    })()
    static rankingOptions = [
        ["", "最近更新"], ["day", "日榜"], ["week", "周榜"],
        ["month", "月榜"], ["year", "年榜"],
    ]

    get base() {
        let configured = ""
        try {
            configured = String(this.loadSetting("base_url") || "").trim()
        } catch (e) {}
        if (configured) return configured.replace(/\/+$/, "")
        return WNACG.defaultBaseUrl
    }

    headers() {
        return {
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:109.0) Gecko/20100101 Firefox/121.0",
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
            "Referer": this.base + "/",
            "Sec-Fetch-Mode": "no-cors",
            "Sec-Fetch-Site": "cross-site",
        }
    }

    /**
     * 所有请求都允许 HTTP/3 回退：TCP 握手被重置时客户端会自动改用 QUIC。
     * 注意 `Network.get` 的第三个参数会被当成 body 传给宿主，必须用 sendRequest。
     */
    async fetchBody(label, url) {
        let headers = this.headers()
        // 目录已在源内做短期缓存，过期后直接 GET，避免先等待一次 HEAD。
        if (label === "detail" || label === "chapters") headers["cache-time"] = "no"
        let res = await Network.sendRequest(
            "GET", url, headers, undefined, { allowHttp3Fallback: true }
        )
        if (res.status !== 200) throw label + " 请求失败: " + res.status
        return res.body
    }

    // 站点的封面有 `//t4...` 和 `////t4...` 两种写法；后者若直接拼
    // `https:` 会变成 `https:////t4...`，既无法请求也无法命中镜像。
    normalizeUrl(url, base) {
        let u = String(url || "").trim()
        if (!u) return ""
        u = u.replace(/^(https?:)\/{2,}/i, "$1//")
        u = u.replace(/^\/{2,}/, "//")
        if (u.startsWith("//")) return "https:" + u
        if (u.startsWith("/")) return (base || this.base) + u
        return u
    }

    // ============ 列表解析 ============
    parseList(body, sharedDoc) {
        let doc = sharedDoc || new HtmlDocument(body)
        let comics = []
        try {
            let items = doc.querySelectorAll(".gallary_item")
            for (let i = 0; i < items.length; i++) {
                let linkEl = items[i].querySelector(".title > a")
                if (!linkEl) continue
                let href = linkEl.attributes["href"] || ""
                let aid = (href.match(/photos-index-aid-(\d+)/) || [])[1]
                if (!aid) continue
                let title = String(linkEl.text || "").trim()
                let img = items[i].querySelector("img")
                let cover = ""
                if (img) {
                    cover = this.normalizeUrl(img.attributes["src"], this.base)
                    if (cover.startsWith("http://")) cover = "https://" + cover.slice(7)
                }
                let infoEl = items[i].querySelector(".info_col")
                let infoText = infoEl ? String(infoEl.text || "").replace(/\s+/g, "") : ""
                let countMatch = infoText.match(/^(\d+)(張圖片|話|话)/)
                let description = ""
                if (countMatch) {
                    let unit = countMatch[2] === "張圖片" ? "页" : "话"
                    description = `${countMatch[1]} ${unit}`
                }
                let comic = { id: aid, title, cover, tags: this.listTags(aid) }
                if (description) {
                    comic.description = description
                }
                comics.push(comic)
            }
        } finally {
            if (!sharedDoc) doc.dispose()
        }
        return comics
    }

    // 是否还有下一页：`span.thispage + a`
    hasNextPage(body, page, sharedDoc) {
        let doc = sharedDoc || new HtmlDocument(body)
        let result = false
        try {
            let current = doc.querySelector("span.thispage")
            if (current) {
                let sibling = current.nextElementSibling
                if (sibling && String(sibling.localName || "").toLowerCase() === "a") {
                    result = true
                }
            }
            if (!result) {
                // 兜底：页尾分页器里出现 page-(N+1)
                let links = doc.querySelectorAll("div.f_left.paginator a")
                for (let i = 0; i < links.length; i++) {
                    let href = String(links[i].attributes["href"] || "")
                    let m = href.match(/albums-(?:index|favorite_ranking)-page-(\d+)/)
                    if (m && parseInt(m[1], 10) > page) {
                        result = true
                        break
                    }
                }
            }
        } finally {
            if (!sharedDoc) doc.dispose()
        }
        return result
    }

    // Share a single parsed document and concurrent identical public list requests.
    _listRequests = new Map()
    async loadListPage(label, url, page) {
        const key = JSON.stringify([label, url, page])
        const existing = this._listRequests.get(key)
        if (existing) return existing
        const request = (async () => {
            const body = await this.fetchBody(label, url)
            const doc = new HtmlDocument(body)
            try {
                const comics = this.parseList(body, doc)
                const next = this.hasNextPage(body, page, doc)
                return { comics, maxPage: next ? page + 1 : page }
            } finally { doc.dispose() }
        })()
        if (this._listRequests.size < 16) this._listRequests.set(key, request)
        try { return await request }
        finally { if (this._listRequests.get(key) === request) this._listRequests.delete(key) }
    }

    // 发现页的筛选：排序与分类可以同时生效
    listUrlFor(ranking, cate, page) {
        let catePart = cate ? "-cate-" + cate : ""
        if (ranking) {
            return this.base + "/albums-favorite_ranking-page-" + page + "-type-" + ranking + catePart + ".html"
        }
        return this.base + "/albums-index-page-" + page + catePart + ".html"
    }

    async loadFilteredList(ranking, cate, page) {
        return this.loadListPage("list", this.listUrlFor(ranking, cate, page), page)
    }

    // ============ 发现 ============
    explore = [
        {
            title: "紳士漫畫-最近更新",
            type: "multiPageComicList",
            optionList: [
                {
                    label: "榜单", type: "select",
                    options: WNACG.rankingOptions.map(r => r.join("-")),
                },
                {
                    label: "分类",
                    type: "select",
                    options: WNACG.categoryChoices.map(c => c.join("-")),
                },
            ],
            load: async (page, options, filters) => {
                const rank = filters?.["榜单"] ?? options?.[0] ?? ""
                const cate = filters?.["分类"] ?? options?.[1] ?? ""
                return this.loadFilteredList(rank, cate, page)
            },
        },
    ]

    // ============ 分类 ============
    category = {
        title: "紳士漫畫",
        parts: [
            {
                name: "分类",
                type: "fixed",
                itemType: "category",
                categories: WNACG.categoryChoices.map(c => c[1]),
                categoryParams: WNACG.categories.map(c => "cate_" + c[0]),
            },
            {
                name: "排行",
                type: "fixed",
                itemType: "category",
                categories: WNACG.rankingOptions.map(r => r[1]),
                categoryParams: WNACG.rankingOptions.map(r => "rank_" + r[0]),
            },
        ],
        enableRankingPage: false,
    }

    categoryComics = {
        load: async (category, param, options, page) => {
            const key = String(param || "")
            if (key.startsWith("rank_")) {
                return this.loadFilteredList(key.slice(5), options?.[0] || "", page)
            }
            const cate = key.startsWith("cate_") ? key.slice(5) : ""
            return this.loadFilteredList(options?.[0] || "", cate, page)
        },
        optionList: [
            {
                label: "排序",
                options: WNACG.rankingOptions.map(r => r.join("-")),
                showWhen: WNACG.categoryChoices.map(c => c[1]),
            },
            {
                label: "分类",
                options: WNACG.categoryChoices.map(c => c.join("-")),
                showWhen: WNACG.rankingOptions.map(r => r[1]),
            },
        ],
    }

    // ============ 搜索 ============
    search = {
        load: async (keyword, options, page) => {
            let url = this.base + "/search/index.php?s=create_time_DESC&q=" +
                encodeURIComponent(keyword) + "&p=" + page
            try {
                return this.loadListPage("search", url, page)
            } catch (e) {
                return { comics: [], maxPage: page }
            }
        },
        optionList: [],
    }

    // ============ 详情 / 章节 ============
    _details = new Map()

    async loadDetail(id, base) {
        let url = base + "/photos-index-aid-" + id + ".html"
        let body = await this.fetchBody("detail", url)
        let doc = new HtmlDocument(body)
        let title = id
        let cover = ""
        let author = ""
        let description = ""
        let tags = []
        let status = 0
        // 用无原型的对象当字典：章节 id 若恰好是 `constructor`、
        // `toString` 这类原型属性名，普通对象会因原型链上有值而被
        // 误判成"已存在"，导致第 2 页起漏掉该章。
        let chapters = Object.create(null)
        let seen = Object.create(null)
        try {
            let h2 = doc.querySelector("h2")
            if (h2) title = String(h2.text || "").trim() || id

            let authorEl = doc.querySelector("div.uwuinfo p")
            if (authorEl) author = String(authorEl.text || "").trim()

            let tagEls = doc.querySelectorAll("div.addtags a.tagshow")
            for (let i = 0; i < tagEls.length; i++) {
                let t = String(tagEls[i].text || "").trim()
                if (t) tags.push(t)
            }

            let coverImg = doc.querySelector("div.uwthumb img")
            if (coverImg) cover = this.normalizeUrl(coverImg.attributes["src"], base)

            let descEl = doc.querySelector("div.asTBcell p")
            if (descEl) {
                description = String(descEl.innerHTML || "")
                    .replace(/<br\s*\/?>/gi, "\n")
                    .replace(/<[^>]+>/g, "")
                    .trim()
            }

            // 状态：`div.uwconn label` 里含「狀態」
            let connEls = doc.querySelectorAll("div.uwconn")
            for (let i = 0; i < connEls.length; i++) {
                let text = String(connEls[i].text || "")
                if (text.indexOf("狀態") !== -1 || text.indexOf("状态") !== -1) {
                    status = text.indexOf("連載中") !== -1 || text.indexOf("连载中") !== -1 ? 0 : 1
                    break
                }
            }

            const appendChapters = page => {
                for (const el of page.querySelectorAll("div.sr_compact a.tagshow")) {
                    const chid = String(el.attributes["data-chid"] || "").trim()
                    if (!chid || seen[chid]) continue
                    seen[chid] = true
                    chapters[chid] = String(el.text || "").trim() || chid
                }
            }
            appendChapters(doc)
            // 单本相册的 photos-index-page-N-aid-X 是缩略图分页，不是目录。
            let lastPage = 1
            for (const link of doc.querySelectorAll("div.f_left.paginator a")) {
                const m = String(link.attributes["href"] || "").match(/photos-index-aid-(\d+)-page-(\d+)\.html/)
                if (m && m[1] === String(id)) lastPage = Math.max(lastPage, Number(m[2]))
            }
            doc.dispose()
            doc = null

            // 每批最多两个请求，按页序合并，避免慢页导致章节乱序。
            if (lastPage > 20) throw "Chapter directory exceeds the 20-page safety limit; please retry or use the official site"
            const limit = lastPage
            for (let p = 2; p <= limit; p += 2) {
                const batch = []
                for (let n = p; n <= Math.min(p + 1, limit); n++) {
                    batch.push(this.fetchBody("chapters", base + "/photos-index-aid-" + id + "-page-" + n + ".html"))
                }
                for (const html of await Promise.all(batch)) {
                    const page = new HtmlDocument(html)
                    try { appendChapters(page) }
                    finally { page.dispose() }
                }
            }
        } finally {
            if (doc) doc.dispose()
        }

        if (!Object.keys(chapters).length) {
            // 无章节时按整本一章处理（部分相册只有一话）
            chapters[id] = "全一话"
        }
        // 站点按新→旧排列，阅读顺序需要反过来
        let reversed = Object.create(null)
        let keys = Object.keys(chapters)
        for (let i = keys.length - 1; i >= 0; i--) {
            reversed[keys[i]] = chapters[keys[i]]
        }

        let tagMap = {}
        if (author) tagMap["作者"] = [author]
        if (status === 0) tagMap["状态"] = ["连载中"]
        else tagMap["状态"] = ["已完结"]
        if (tags.length) tagMap["标签"] = tags

        this.rememberTags(id, tags)
        return new ComicDetails({
            id: String(id),
            title: title,
            cover: cover,
            description: description,
            tags: WNACG.detailTags(tagMap, "标签"),
            chapters: { "每一话": reversed },
        })
    }

    // 只替换 CDN 主机名；路径和 verify 签名保持原样。站点的图片镜像
    // 共用签名，2026-12-27 实测 img4.wnimg3.cfd 整话 67/67 成功。
    _mirrorUrl(url) {
        const u = this.normalizeUrl(url)
        if (/^https?:\/\/img\d+\.wnimg2\.cfd\//i.test(u)) {
            return u.replace(/^https?:\/\/img\d+\.wnimg2\.cfd\//i, "https://img4.wnimg3.cfd/")
        }
        if (/^https?:\/\/t\d+\.wnimg2\.cfd\//i.test(u)) {
            return u.replace(/^(https?:\/\/)t(\d+)\.wnimg2\.cfd\//i, "$1t$2.wnimg3.cfd/")
        }
        return u
    }

    // VeneraX 的 `http_client: dart:io` 标记会在发送前被客户端摘掉，
    // 命中共享连接池；不要把它写进页面请求头。未命中镜像的 URL 保留
    // 原传输方式。正文首次失败时退回原始签名 URL 的 HTTP/3 路径。
    _imageConfig(original, useMirror) {
        const headers = this.headers()
        headers["Referer"] = this.base + "/"
        headers["Accept"] = "image/avif,image/webp,image/png,image/*;q=0.8,*/*;q=0.5"
        const mirror = this._mirrorUrl(original)
        if (useMirror && mirror !== original) {
            headers.http_client = "dart:io"
            return {
                url: mirror,
                headers: headers,
                onLoadFailed: () => this._imageConfig(original, false),
            }
        }
        return { url: original, headers: headers }
    }

    comic = {
        loadInfo: async id => {
            const base = this.base
            const key = base + "/" + id
            const cached = this._details.get(key)
            if (cached && Date.now() < cached.until) return cached.result
            const entry = { result: this.loadDetail(id, base), until: Infinity }
            this._details.set(key, entry)
            if (this._details.size > 24) this._details.delete(this._details.keys().next().value)
            try {
                const detail = await entry.result
                entry.until = Date.now() + 60000
                return detail
            } catch (error) {
                if (this._details.get(key) === entry) this._details.delete(key)
                throw error
            }
        },

        loadEp: async (comicId, epId) => {
            // 章节页是 photos-gallery-aid-<chid>.html（index → gallery）
            let url = this.base + "/photos-gallery-aid-" + epId + ".html"
            let body = await this.fetchBody("gallery", url)
            let images = []

            // 页面把图片清单写成 JS 数组：
            //   var imglist = [{ url: fast_img_host+"//img5.../i-000.jpg?verify=..", caption: "[i-000]"}, ...]
            // 第一项是 [cover]，不是正文页，必须排除。
            let itemRe = /\{\s*url:\s*fast_img_host\s*\+\s*"([^"]+)"\s*,\s*caption:\s*"([^"]*)"\s*\}/g
            let m
            while ((m = itemRe.exec(body)) !== null) {
                let u = String(m[1] || "").trim()
                let caption = String(m[2] || "")
                if (!u || caption.indexOf("[cover]") !== -1) continue
                if (u.startsWith("//")) u = "https:" + u
                if (images.indexOf(u) === -1) images.push(u)
            }

            // 兜底：直接从 HTML 里扫图片地址（排除封面）
            if (!images.length) {
                let re = /\/\/[^\s"'\\]+\.(?:jpeg|jpg|png|webp|gif)(?:\?[^\s"'\\]*)?/gi
                while ((m = re.exec(body)) !== null) {
                    let u = "https:" + m[0]
                    if (/\/cover\.[a-z]+/i.test(u)) continue
                    if (images.indexOf(u) === -1) images.push(u)
                }
            }

            if (!images.length) throw "未解析到图片"
            return { images: images }
        },

        onImageLoad: (url) => this._imageConfig(String(url), true),

        onThumbnailLoad: (url) => {
            const original = this.normalizeUrl(url)
            const mirror = this._mirrorUrl(original)
            const headers = this.headers()
            headers["Referer"] = this.base + "/"
            if (mirror !== original) headers.http_client = "dart:io"
            return { url: mirror, headers: headers }
        },
    }

    settings = {
        base_url: {
            title: "站点地址",
            type: "input",
            validator: "^https?://.+$",
            default: WNACG.defaultBaseUrl,
        },
    }
}
