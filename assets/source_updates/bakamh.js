/**
 * 巴卡漫画 / MIWU 迷雾漫画
 * 参考 keiyoushi/extensions-source 的 zh.bakamh (versionCode 15, Apache-2.0)
 * https://github.com/keiyoushi/extensions-source/tree/main/src/zh/bakamh
 * 按 VeneraX 的筛选接口重写。分类取自 miwumiwu.cv 高级搜索的 genre[]。
 */
class BakaMH extends ComicSource {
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

    name = "巴卡漫画"
    key = "bakamh"
    version = "1.0.1"
    minAppVersion = "1.6.0"
    url = "https://gh-proxy.com/https://raw.githubusercontent.com/saber1008611/venera-configs/main/bakamh.js"
    site = "https://miwumiwu.cv"

    settings = {
        base_url: {
            title: "自定义基础 URL",
            type: "input",
            validator: "^https://[a-zA-Z0-9.-]+/*$",
            default: this.site,
        },
    }

    get base() {
        return String(this.loadSetting("base_url") || this.site).trim().replace(/\/+$/, "")
    }

    account = {
        loginWithWebview: {
            url: this.site + "/",
            // 新版 VeneraX 还会检查同站的 WordPress 登录会话，支持不跳转的弹窗登录。
            checkStatus: url => url.startsWith(this.base + "/wp-admin/profile.php") ||
                url.startsWith(this.base + "/user-settings/"),
        },
        logout: () => Network.deleteCookies(this.base + "/"),
    }

    // Venera 用第一个连字符分隔 key 和标题。站点的 slug 只在发请求时还原。
    // 两个中文分类的 value 本身就是小写百分号编码，不能提前解码。
    static genres = [
        ["bl", "BL", "bl"],
        ["allAges", "全年龄", "all-ages-manhwa"],
        ["animation", "动画", "animation"],
        ["doujinshi", "同人志", "doujinshi"],
        ["manga", "日漫", "manga"],
        ["jaManga", "日语日漫", "%e6%97%a5%e8%af%ad%e6%97%a5%e6%bc%ab"],
        ["zhManga", "汉化日漫", "%e6%b1%89%e5%8c%96%e6%97%a5%e6%bc%ab"],
        ["enManhwa", "英文漫画", "en-manhwa"],
        ["manhwa", "韩漫", "manhwa"],
    ]
    static statuses = [
        ["ongoing", "连载中", "on-going"], ["end", "完结", "end"],
        ["canceled", "停刊", "canceled"], ["hold", "休刊", "on-hold"],
        ["upcoming", "即将推出", "upcoming"],
    ]
    static sorts = [
        ["latest", "最近更新", "latest"], ["rating", "评分", "rating"],
        ["views", "浏览最多", "views"], ["new", "新上架", "new-manga"],
        ["relevance", "相关性", ""],
    ]

    static choices(rows) {
        return rows.map(([key, name]) => key + "-" + name)
    }

    static values(rows, raw) {
        if (typeof raw === "string" && raw.startsWith("[")) raw = JSON.parse(raw)
        const keys = Array.isArray(raw) ? raw : [raw]
        return rows.filter(([key]) => keys.includes(key)).map(row => row[2])
    }

    filters(search) {
        const sorts = BakaMH.choices(BakaMH.sorts)
        if (search) sorts.unshift(sorts.pop())
        else sorts.pop()
        return [
            { label: "排序", type: "select", options: sorts, default: search ? "relevance" : "latest" },
            { label: "分类", type: "select", options: ["all-全部", ...BakaMH.choices(BakaMH.genres)], default: "all" },
            { label: "作者", type: "text", default: "" },
            { label: "状态", type: "select", options: ["all-全部", ...BakaMH.choices(BakaMH.statuses)], default: "all" },
            { label: "标签（逗号分隔，最多 10 个）", type: "text", default: "" },
            { label: "标签条件", type: "select", options: ["and-包含全部", "or-包含任一"], default: "and" },
        ]
    }

    readFilters(groups, options, filters) {
        const result = {}
        groups.forEach((group, i) => {
            result[group.label] = filters?.[group.label] ?? options?.[i] ?? group.default
        })
        return result
    }

    explore = [{
        title: this.name,
        type: "multiPageComicList",
        optionList: this.filters(false),
        load: (page, options, filters) =>
            this.list("", page, this.readFilters(this.explore[0].optionList, options, filters)),
    }]

    search = {
        optionList: this.filters(true),
        load: (keyword, options, page, filters) =>
            this.list(keyword, page, this.readFilters(this.search.optionList, options, filters)),
    }

    category = {
        title: this.name,
        parts: [
            {
                name: "分类", type: "fixed", itemType: "category",
                categories: ["全部漫画", ...BakaMH.genres.map(row => row[1])],
                categoryParams: ["all", ...BakaMH.genres.map(row => "genre:" + row[0])],
            },
            {
                name: "状态", type: "fixed", itemType: "category",
                categories: BakaMH.statuses.map(row => row[1]),
                categoryParams: BakaMH.statuses.map(row => "status:" + row[0]),
            },
        ],
    }

    categoryComics = {
        optionList: [
            { label: "排序", options: BakaMH.choices(BakaMH.sorts.slice(0, -1)) },
            {
                label: "分类", options: ["all-全部", ...BakaMH.choices(BakaMH.genres)],
                showWhen: ["全部漫画", "作者", "标签", ...BakaMH.statuses.map(row => row[1])],
            },
            {
                label: "状态", options: ["all-全部", ...BakaMH.choices(BakaMH.statuses)],
                showWhen: ["全部漫画", "作者", "标签", ...BakaMH.genres.map(row => row[1])],
            },
        ],
        load: (category, param, options, page) => {
            // 客户端只传可见组的值，已固定的分类或状态不占位置。
            const visible = this.categoryComics.optionList.filter(g => !g.showWhen || g.showWhen.includes(category))
            const f = this.readFilters(visible, options)
            const route = String(param || "")
            if (route.startsWith("genre:")) f["分类"] = route.slice(6)
            if (route.startsWith("status:")) f["状态"] = route.slice(7)
            if (route.startsWith("author:")) f["作者"] = route.slice(7)
            if (route.startsWith("tag:")) f["标签"] = route.slice(4)
            return this.list("", page, f)
        },
    }

    listUrl(keyword, page, f) {
        const params = []
        const add = (k, v) => params.push(encodeURIComponent(k) + "=" + encodeURIComponent(v))
        add("s", String(keyword || "").trim())
        add("post_type", "wp-manga")
        for (const v of BakaMH.values(BakaMH.genres, f["分类"]).slice(0, 1)) add("genre[]", v)
        add("op", "")
        add("author", String(f["作者"] || "").trim())
        for (const v of BakaMH.values(BakaMH.statuses, f["状态"]).slice(0, 1)) add("status[]", v)
        const tags = String(f["标签（逗号分隔，最多 10 个）"] || f["标签"] || "")
            .split(/[,，]/).map(s => s.trim()).filter(Boolean)
        if (tags.length > 10) throw "最多可选 10 个标签"
        add("tags", tags.join(","))
        add("tag_op", f["标签条件"] === "or" ? "or" : "and")
        const sort = BakaMH.values(BakaMH.sorts, f["排序"] || "latest")[0]
        if (sort) add("m_orderby", sort)
        return this.base + (page > 1 ? "/page/" + page + "/" : "/") + "?" + params.join("&")
    }

    // 与 Mihon 源一样，页面请求限制为每秒两次，避免批量更新时收到 429。
    nextRequest = 0
    async document(url, parse) {
        const now = Date.now()
        const start = Math.max(now, this.nextRequest)
        this.nextRequest = start + 510
        if (start > now) await new Promise(resolve => setTimeout(resolve, start - now))
        // 对齐 Mihon 的 Fetch.DOCUMENT。保留客户端自己的 User-Agent 和会话。
        const response = await Network.sendRequest("GET", url, {
            Referer: this.base + "/",
            Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8",
            "Accept-Language": "zh-CN,zh;q=0.9",
            "Upgrade-Insecure-Requests": "1",
            "Sec-Fetch-Dest": "document",
            "Sec-Fetch-Mode": "navigate",
            "Sec-Fetch-Site": "same-origin",
            "Sec-Fetch-User": "?1",
        }, null, { bakaDocument: true })
        const body = response.body || ""
        // 标准挑战由 Venera 的网络层处理，源本身不启动验证。
        if (response.status === 429) throw "请求过于频繁，请稍后重试"
        if (response.status !== 200) throw "巴卡漫画请求失败（HTTP " + response.status + "）"
        if (body.includes('data-mw-kind="challenge"')) throw "站点未返回漫画页面，请在浏览器中检查站点访问状态"
        const doc = new HtmlDocument(body)
        try {
            return parse(doc)
        } finally {
            doc.dispose()
        }
    }

    text(el) {
        return (el?.text || "").trim().replace(/\s+/g, " ")
    }

    image(img, pageUrl) {
        if (!img) return ""
        const a = img.attributes
        const src = (a["data-src"] || a["data-lazy-src"] || a["data-lzl-src"] ||
            a["data-cfsrc"] || a["data-manga-src"] || a.srcset?.trim().split(/\s+/)[0] || a.src || "").trim()
        if (!src || /^data:/i.test(src)) return ""
        if (/^https?:\/\//i.test(src)) return src
        if (src.startsWith("//")) return pageUrl.split(":")[0] + ":" + src
        return (src.startsWith("/") ? this.base : pageUrl.split("?")[0]) + src
    }

    async list(keyword, page, f) {
        page = Math.max(1, Number(page) || 1)
        const url = this.listUrl(keyword, page, f)
        return this.document(url, doc => {
            const comics = []
            const seen = new Set()
            const cards = doc.querySelectorAll("article.mkjp-sr__item")
            for (const card of cards) {
                const link = card.querySelector(".mkjp-sr__title a")
                const id = this.comicId(link?.attributes.href)
                const title = this.text(link)
                if (!id || !title || seen.has(id)) continue
                seen.add(id)
                const tags = card.querySelectorAll(".mkjp-sr__genre, .mkjp-sr__status").map(a => this.text(a))
                const latest = this.text(card.querySelector(".mkjp-sr__chapter"))
                const author = this.text(card.querySelector('.mkjp-sr__credits a[href*="/author/"]'))
                comics.push(new Comic({
                    id, title, cover: this.image(card.querySelector("img"), url),
                    subtitle: [author, latest].filter(Boolean).join(" · "), tags: BakaMH.filterTags(tags),
                }))
            }
            if (cards.length && !comics.length) throw "未识别到漫画链接，请检查站点地址"
            const next = doc.querySelector('div.nav-previous, a.nextpostslink, #navigation-ajax, a.next, a[rel="next"]')
            return { comics, maxPage: comics.length && next ? page + 1 : page }
        })
    }

    comicId(link) {
        return String(link || "").match(/\/manhwa\/(\d+)(?:[/?#]|$)/i)?.[1] || null
    }

    detailUrl(id) {
        return this.base + "/manhwa/" + id + "/"
    }

    chapterUrl(id, ep) {
        return this.detailUrl(id) + ep + "/"
    }

    async detail(id) {
        const url = this.detailUrl(id)
        return this.document(url, doc => {
            const title = this.text(doc.querySelector("h1.mkjp-mh__title"))
            if (!title) throw "无法解析漫画详情，请检查基础 URL"
            const tags = {}
            for (const [label, selector] of [
                ["作者", ".mkjp-mh__by a"], ["分类", ".mkjp-mh__genres a"],
                ["状态", ".mkjp-mh__badge"], ["标签", '.mkjp-md__tags a[href*="/manhwa-tag/"]'],
            ]) {
                const values = doc.querySelectorAll(selector).map(a => this.text(a)).filter(Boolean)
                if (values.length) tags[label] = [...new Set(values)]
            }
            const rows = doc.querySelectorAll("ul.version-chap > li")
            const chapters = new Map()
            let updateTime
            for (const row of rows) {
                // 同一话的缩略图和文字各有一条链接。排除仅有缩略图或占位链接的锁定话。
                const link = row.querySelector(".mkjp-chapter__text a") ||
                    row.querySelectorAll("a").find(a => !a.querySelector("img") && this.text(a))
                const path = (link?.attributes.href || "").trim().match(/\/manhwa\/(\d+)\/([^/?#]+)\/?(?:[?#].*)?$/i)
                if (!path || path[1] !== String(id)) continue
                chapters.set(path[2], this.text(link))
                if (!updateTime) updateTime = this.text(row.querySelector(".chapter-release-date i"))
            }
            const ordered = [...chapters].reverse()
            if (!ordered.length && doc.querySelector('.mkjp-ea-lock [data-target="#form-login"], .content-blocked.login-required')) {
                throw "请在漫画源设置中登录巴卡漫画后刷新详情"
            }
            if (!ordered.length) throw "没有可用章节，请在站点确认作品的访问要求"
            const alt = this.text(doc.querySelector(".mkjp-mh__alt"))
            const summary = this.text(doc.querySelector(".mkjp-summary__text"))
            return new ComicDetails({
                title, url, tags: BakaMH.detailTags(tags, "分类", "标签"), updateTime,
                cover: this.image(doc.querySelector(".mkjp-mh__cover img"), url),
                subtitle: tags["作者"]?.join("、") || "",
                description: [alt && alt !== title ? "别名：" + alt : "", summary].filter(Boolean).join("\n\n"),
                chapters: { "每一话": Object.fromEntries(ordered) },
            })
        })
    }

    async pages(id, ep) {
        const url = this.chapterUrl(id, ep)
        const parse = doc => {
            const lock = doc.querySelector(".mkjp-ea-lock__title, .mkjp-tool-warning")
            if (doc.querySelector('.mkjp-ea-lock [data-target="#form-login"], .content-blocked.login-required')) {
                throw "请在漫画源设置中登录巴卡漫画后重试。若登录已过期，请退出后重新登录。"
            }
            if (lock) throw this.text(lock) || "本章暂不可用"
            let nodes = doc.querySelectorAll("img.wp-manga-chapter-img")
            if (!nodes.length) {
                nodes = doc.querySelectorAll("div.page-break img, li.blocks-gallery-item img, .reading-content .text-left img")
            }
            const images = nodes
                .map(img => this.image(img, url)).filter(Boolean)
            if (!images.length) throw "未找到本章图片，请在站点检查章节是否可读"
            return { images }
        }
        const result = await this.document(url, doc => doc.querySelector("#single-pager") ? null : parse(doc))
        return result || this.document(url + "?style=list", parse)
    }

    comic = {
        loadInfo: id => this.detail(id),
        loadEp: (id, ep) => this.pages(id, ep),
        onImageLoad: (url, id, ep) => ({ url, headers: { Referer: this.chapterUrl(id, ep) } }),
        onThumbnailLoad: url => ({ url, headers: { Referer: this.base + "/" } }),
        link: {
            domains: ["miwumiwu.cv", "miwumh.com"],
            linkToId: link => this.comicId(link),
        },
        onClickTag: (namespace, tag) => {
            let param
            if (namespace === "作者") param = "author:" + tag
            if (namespace === "标签") param = "tag:" + tag
            if (namespace === "分类" || namespace === "状态") {
                const genre = namespace === "分类"
                const row = (genre ? BakaMH.genres : BakaMH.statuses).find(r => r[1] === tag)
                if (row) param = (genre ? "genre:" : "status:") + row[0]
            }
            const keyword = namespace === "作者" || namespace === "标签" ? namespace : tag
            return param ? { action: "category", keyword, param } : { action: "search", keyword: tag }
        },
    }
}
