/**
 * Hitomi 无代理源。
 * 协议对照 yuzono/cursed-manga-extensions 的 all.hitomi：
 * 公开只读接口，无需登录、Cookie、API key 或代理配置。
 * 图片统一使用服务端 WebP 路径，避免依赖 Venera 对 AVIF 的解码支持。
 */
class Hitomi extends ComicSource {
    // 与现有源一致的标签屏蔽同义写法；命中题材后交给 Venera 的屏蔽规则。
    static filterTags(tags) {
        const genre = /^(?:bl|ｂｌ|bl向|bl漫[画畫]|男同|男同性[恋戀]|耽美(?:花[園园])?|yaoi|boys?['’]?\s*love)(?:\s*[♀♂])?$/i
        if (!tags.some(t => typeof t === "string" && genre.test(t.trim()))) return tags
        const names = ["BL", "男同", "耽美", "Yaoi", "Boys' Love", "Boys’ Love"]
        const seen = new Set(tags.map(t => String(t).toLowerCase()))
        return tags.concat(names.filter(t => !seen.has(t.toLowerCase())))
    }

    static ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    // [选项 key, 显示名, 语义标识]；key 不能含连字符。
    static sorts = [
        ["index", "最新收录", "index"],
        ["published", "按发布日期", "published"],
        ["today", "今日热门", "today"],
        ["week", "本周热门", "week"],
        ["month", "本月热门", "month"],
        ["year", "年度热门", "year"],
        ["random", "随机探索", "random"],
    ]

    static languages = [
        ["all", "全部语言"],
        ["chinese", "中文"],
        ["japanese", "日本語"],
        ["english", "English"],
        ["korean", "한국어"],
        ["russian", "Русский"],
        ["spanish", "Español"],
        ["french", "Français"],
        ["german", "Deutsch"],
        ["portuguese", "Português"],
        ["italian", "Italiano"],
        ["polish", "Polski"],
        ["vietnamese", "Tiếng Việt"],
        ["indonesian", "Bahasa Indonesia"],
        ["turkish", "Türkçe"],
        ["arabic", "العربية"],
        ["ukrainian", "Українська"],
        ["czech", "Čeština"],
        ["hungarian", "Magyar"],
        ["danish", "Dansk"],
        ["estonian", "Eesti"],
        ["esperanto", "Esperanto"],
        ["catalan", "Català"],
        ["hindi", "हिन्दी"],
        ["javanese", "Basa Jawa"],
        ["cebuano", "Cebuano"],
    ]

    static types = [
        ["all", "全部类型"],
        ["doujinshi", "同人志"],
        ["manga", "漫画"],
        ["artistcg", "画师 CG"],
        ["gamecg", "游戏 CG"],
        ["imageset", "图集"],
        ["anime", "动画"],
    ]

    static typeLabels = {
        anime: "动画", artistcg: "画师 CG", doujinshi: "同人志",
        gamecg: "游戏 CG", imageset: "图集", manga: "漫画",
    }

    static languageLabels = {
        all: "全部语言", chinese: "中文", japanese: "日本語", english: "English",
        korean: "한국어", russian: "Русский", spanish: "Español", french: "Français",
        german: "Deutsch", portuguese: "Português", italian: "Italiano", polish: "Polski",
        vietnamese: "Tiếng Việt", indonesian: "Bahasa Indonesia", turkish: "Türkçe",
        arabic: "العربية", ukrainian: "Українська", czech: "Čeština", hungarian: "Magyar",
        danish: "Dansk", estonian: "Eesti", esperanto: "Esperanto", catalan: "Català",
        hindi: "हिन्दी", javanese: "Basa Jawa", cebuano: "Cebuano",
    }

    static textFields = [
        ["标签（逗号分隔，-排除）", "tag"],
        ["作者", "artist"],
        ["社团", "group"],
        ["原作", "series"],
        ["角色", "character"],
        ["男性标签", "male"],
        ["女性标签", "female"],
    ]

    static pageSize = 16

    name = "Hitomi"
    key = "hitomi"
    version = "1.0.5"
    minAppVersion = "1.6.0"
    url = "https://gh-proxy.com/https://raw.githubusercontent.com/saber1008611/venera-configs/main/hitomi.js"
    site = "https://hitomi.la"
    ltn = "https://ltn.gold-usergeneratedcontent.net"
    cdn = "gold-usergeneratedcontent.net"

    _galleries = new Map()
    _blocks = new Map()
    _gg = null
    _ggAt = 0
    _ggTask = null
    _ggLoaded = false
    _indexVersion = null
    _indexVersionAt = 0
    _maxPages = new Map()
    _randomSeeds = new Map()

    static choices(rows) {
        return rows.map(([key, label]) => key + "-" + label)
    }

    static optionKey(rows, raw, fallback) {
        if (Array.isArray(raw)) raw = raw[0]
        if (typeof raw === "string" && raw.startsWith("[")) {
            try { raw = JSON.parse(raw)[0] } catch (_) { /* 按普通选项值处理。 */ }
        }
        const value = raw == null ? "" : String(raw)
        const row = rows.find(([key, label, api]) => value === key || value === key + "-" + label || value === label || value === api)
        return row ? row[0] : fallback
    }

    filters() {
        return [
            { label: "排序", type: "select", options: Hitomi.choices(Hitomi.sorts), default: "index" },
            { label: "语言", type: "select", options: Hitomi.choices(Hitomi.languages), default: "all" },
            {
                label: "类型", type: "multi-select",
                options: Hitomi.types.filter(([key]) => key !== "all").map(([value, label]) => ({ value, label })),
                default: Hitomi.types.filter(([key]) => key !== "all").map(([key]) => key),
            },
            ...Hitomi.textFields.map(([label]) => ({ label, type: "text", default: "" })),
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
        optionList: this.filters(),
        load: (page, options, filters) =>
            this.list("", page, this.readFilters(this.explore[0].optionList, options, filters)),
    }]

    search = {
        optionList: this.filters(),
        load: (keyword, options, page, filters) =>
            this.list(keyword, page, this.readFilters(this.search.optionList, options, filters)),
    }

    category = {
        title: this.name,
        parts: [
            {
                name: "排序", type: "fixed", itemType: "category",
                categories: Hitomi.sorts.filter(row => row[0] !== "random").map(row => row[1]),
                categoryParams: Hitomi.sorts.filter(row => row[0] !== "random").map(row => "sort:" + row[0]),
            },
            {
                name: "语言", type: "fixed", itemType: "category",
                categories: Hitomi.languages.filter(row => row[0] !== "all").map(row => row[1]),
                categoryParams: Hitomi.languages.filter(row => row[0] !== "all").map(row => "language:" + row[0]),
            },
            {
                name: "类型", type: "fixed", itemType: "category",
                categories: Hitomi.types.filter(row => row[0] !== "all").map(row => row[1]),
                categoryParams: Hitomi.types.filter(row => row[0] !== "all").map(row => "type:" + row[0]),
            },
        ],
    }

    categoryComics = {
        optionList: [
            {
                label: "排序", type: "select", options: Hitomi.choices(Hitomi.sorts.filter(row => row[0] !== "random")), default: "index",
                showWhen: [
                    ...Hitomi.languages.filter(row => row[0] !== "all").map(row => row[1]),
                    ...Hitomi.types.filter(row => row[0] !== "all").map(row => row[1]),
                ],
            },
            {
                label: "语言", type: "select", options: Hitomi.choices(Hitomi.languages), default: "all",
                showWhen: [
                    ...Hitomi.sorts.filter(row => row[0] !== "random").map(row => row[1]),
                    ...Hitomi.types.filter(row => row[0] !== "all").map(row => row[1]),
                ],
            },
            {
                label: "类型", type: "select", options: Hitomi.choices(Hitomi.types), default: "all",
                showWhen: [
                    ...Hitomi.sorts.filter(row => row[0] !== "random").map(row => row[1]),
                    ...Hitomi.languages.filter(row => row[0] !== "all").map(row => row[1]),
                ],
            },
            // 分类页的 optionList 只放选择项；高级文本筛选在发现与搜索中使用。
        ],
        load: (category, param, options, page) => {
            const visible = this.categoryComics.optionList.filter(g => !g.showWhen || g.showWhen.includes(category))
            const f = this.readFilters(visible, options)
            const route = String(param || "")
            if (route.startsWith("sort:")) f["排序"] = route.slice(5)
            if (route.startsWith("language:")) f["语言"] = route.slice(9)
            if (route.startsWith("type:")) f["类型"] = route.slice(5)
            return this.list("", page, f)
        },
    }

    static cleanToken(value) {
        return String(value == null ? "" : value).replace(/["\\]/g, "").trim()
    }

    static selectedTypes(raw) {
        let values = raw
        if (values == null) values = []
        if (typeof values === "string") {
            const text = values.trim()
            if (!text) values = []
            else if (text.startsWith("[")) {
                try { values = JSON.parse(text) } catch (_) { values = [] }
            } else values = text.split(",")
        }
        if (!Array.isArray(values)) values = [values]
        return Hitomi.types.filter(([key]) => key !== "all" && values.some(value => {
            const token = String(value == null ? "" : value).trim()
            return token === key || token === Hitomi.typeLabels[key] || token === "type:" + key || token.startsWith(key + "-")
        })).map(([key]) => key)
    }

    buildTerms(keyword, f) {
        const terms = String(keyword == null ? "" : keyword).trim().toLowerCase().split(/\s+/).filter(Boolean)
        const sort = Hitomi.optionKey(Hitomi.sorts, f["排序"], "index")
        const language = Hitomi.optionKey(Hitomi.languages, f["语言"], "all")
        const realTypes = Hitomi.types.filter(([key]) => key !== "all").map(([key]) => key)
        const selectedTypes = Hitomi.selectedTypes(f["类型"])
        if (selectedTypes.length > 0 && selectedTypes.length < realTypes.length) {
            if (selectedTypes.length === 1) terms.push("type:" + selectedTypes[0])
            else for (const type of realTypes) if (!selectedTypes.includes(type)) terms.push("-type:" + type)
        }
        for (const [label, field] of Hitomi.textFields) {
            const raw = String(f[label] == null ? "" : f[label])
            for (let token of raw.split(/[,，]/)) {
                token = token.trim()
                if (!token) continue
                const negative = token.startsWith("-")
                const value = Hitomi.cleanToken(negative ? token.slice(1) : token).toLowerCase()
                if (!value) continue
                terms.push((negative ? "-" : "") + field + ":" + value)
            }
        }
        const positive = []
        const negative = []
        for (const term of terms) {
            if (!term || term === "-") continue
            if (term.startsWith("-")) negative.push(term.slice(1))
            else positive.push(term)
        }
        return { sort, language, positive, negative }
    }

    nozomiList(sort, language) {
        if (sort === "index") return { url: this.ltn + "/index-" + language + ".nozomi", offset: 0, length: null }
        if (sort === "published") return { url: this.ltn + "/date/published-" + language + ".nozomi", offset: 0, length: null }
        if (sort === "random") return { url: this.ltn + "/popular/year-" + language + ".nozomi", offset: 0, length: null }
        if (["today", "week", "month", "year"].includes(sort)) {
            return { url: this.ltn + "/popular/" + sort + "-" + language + ".nozomi", offset: 0, length: null }
        }
        return { url: this.ltn + "/index-" + language + ".nozomi", offset: 0, length: null }
    }

    static u32(bytes, pos) {
        return ((bytes[pos] << 24) | (bytes[pos + 1] << 16) | (bytes[pos + 2] << 8) | bytes[pos + 3]) >>> 0
    }

    static u64(bytes, pos) {
        return Hitomi.u32(bytes, pos) * 4294967296 + Hitomi.u32(bytes, pos + 4)
    }

    static compareBytes(a, b) {
        const length = Math.min(a.length, b.length)
        for (let i = 0; i < length; i++) {
            if (a[i] !== b[i]) return a[i] < b[i] ? -1 : 1
        }
        return 0
    }

    sleep(ms) {
        return new Promise(resolve => setTimeout(resolve, ms))
    }

    headers(range, shared = true, cacheLong = false) {
        const result = {
            Accept: "*/*",
            Referer: this.site + "/",
            "User-Agent": Hitomi.ua,
        }
        if (!shared) result.http_client = "dart:io"
        if (cacheLong) result["cache-time"] = "long"
        if (range) result.Range = "bytes=" + range[0] + "-" + range[1]
        return result
    }

    async text(url, tries = 2, shared = true, cacheLong = false) {
        let last
        for (let attempt = 0; attempt < tries; attempt++) {
            try {
                const response = await Network.sendRequest("GET", url, this.headers(null, shared, cacheLong), null)
                if ((response.status >= 500) && attempt + 1 < tries) {
                    last = "Hitomi 请求失败（HTTP " + response.status + "）"
                    await this.sleep(500 * (attempt + 1))
                    continue
                }
                return response
            } catch (error) {
                last = error
                if (attempt + 1 < tries) await this.sleep(500 * (attempt + 1))
            }
        }
        throw last || "Hitomi 请求失败"
    }

    async bytes(url, range = null, tries = 3, shared = true) {
        let last
        for (let attempt = 0; attempt < tries; attempt++) {
            try {
                const response = await Network.fetchBytes("GET", url, this.headers(range, shared), null)
                if ((response.status >= 500) && attempt + 1 < tries) {
                    last = "Hitomi 请求失败（HTTP " + response.status + "）"
                    await this.sleep(500 * (attempt + 1))
                    continue
                }
                return response
            } catch (error) {
                last = error
                if (attempt + 1 < tries) await this.sleep(500 * (attempt + 1))
            }
        }
        throw last || "Hitomi 请求失败"
    }

    httpError(message, status) {
        const error = new Error(message)
        error.httpStatus = status
        return error
    }

    unknownTerm(term) {
        return this.httpError("Hitomi 未找到关键词或标签：" + term, 404)
    }

    header(response, name) {
        const headers = response && response.headers || {}
        const key = Object.keys(headers).find(k => k.toLowerCase() === name)
        return key ? headers[key] : null
    }

    async getIndexVersion() {
        if (this._indexVersion && Date.now() - this._indexVersionAt < 60000) return this._indexVersion
        const response = await this.text(this.ltn + "/galleriesindex/version?_=" + Date.now(), 2)
        if (response.status !== 200) throw "Hitomi 索引版本请求失败（HTTP " + response.status + "）"
        const version = String(response.body == null ? "" : response.body).trim()
        if (!/^\d+$/.test(version)) throw "Hitomi 索引版本格式异常"
        this._indexVersion = version
        this._indexVersionAt = Date.now()
        return version
    }

    decodeNode(bytes) {
        if (bytes.length !== 464) throw "Hitomi 索引节点长度异常"
        let p = 0
        const numberOfKeys = Hitomi.u32(bytes, p)
        p += 4
        if (numberOfKeys > 16) throw "Hitomi 索引节点键数量异常"
        const keys = []
        for (let i = 0; i < numberOfKeys; i++) {
            if (p + 4 > bytes.length) throw "Hitomi 索引节点截断"
            const keySize = Hitomi.u32(bytes, p)
            p += 4
            if (keySize === 0 || keySize > 32 || p + keySize > bytes.length) throw "Hitomi 索引节点键长度异常"
            keys.push(bytes.slice(p, p + keySize))
            p += keySize
        }
        if (p + 4 > bytes.length) throw "Hitomi 索引节点截断"
        const numberOfDatas = Hitomi.u32(bytes, p)
        p += 4
        if (numberOfDatas > 16) throw "Hitomi 索引节点数据数量异常"
        const datas = []
        for (let i = 0; i < numberOfDatas; i++) {
            if (p + 12 > bytes.length) throw "Hitomi 索引节点截断"
            const offset = Hitomi.u64(bytes, p)
            const length = Hitomi.u32(bytes, p + 8)
            p += 12
            datas.push({ offset, length })
        }
        const subnodes = []
        for (let i = 0; i < 17; i++) {
            if (p + 8 > bytes.length) throw "Hitomi 索引节点截断"
            subnodes.push(Hitomi.u64(bytes, p))
            p += 8
        }
        return { keys, datas, subnodes }
    }

    async getNode(address, version) {
        const response = await this.bytes(this.ltn + "/galleriesindex/galleries." + version + ".index", [address, address + 463], 3)
        if (response.status !== 206 && response.status !== 200) throw "Hitomi 索引节点请求失败（HTTP " + response.status + "）"
        const bytes = new Uint8Array(response.body)
        if (response.status === 200 && bytes.length > 464) throw "Hitomi 索引节点未按范围返回"
        return this.decodeNode(bytes)
    }

    async findPlain(query) {
        const hash = new Uint8Array(Convert.sha256(Convert.encodeUtf8(query)))
        const key = hash.slice(0, 4)
        const version = await this.getIndexVersion()
        let address = 0
        for (let depth = 0; depth < 32; depth++) {
            const node = await this.getNode(address, version)
            if (!node.keys.length) return null
            let where = node.keys.length
            let found = -1
            for (let i = 0; i < node.keys.length; i++) {
                const compared = Hitomi.compareBytes(key, node.keys[i])
                if (compared <= 0) {
                    where = i
                    if (compared === 0) found = i
                    break
                }
            }
            if (found >= 0) {
                const data = node.datas[found]
                if (!data || data.length <= 4) return null
                return {
                    url: this.ltn + "/galleriesindex/galleries." + version + ".data",
                    offset: data.offset + 4,
                    length: data.length - 4,
                }
            }
            if (!node.subnodes.some(value => value !== 0)) return null
            const next = node.subnodes[where]
            if (!next) return null
            address = next
        }
        throw "Hitomi 索引查询层数异常"
    }

    async resolveTerm(term, language) {
        const query = String(term).replace(/_/g, " ")
        const colon = query.indexOf(":")
        if (colon >= 0) {
            const namespace = query.slice(0, colon)
            let tag = query.slice(colon + 1)
            let area = namespace
            let listLanguage = language
            if (namespace === "female" || namespace === "male") {
                area = "tag"
                tag = query
            } else if (namespace === "language") {
                area = null
                listLanguage = tag
                tag = "index"
            } else if (namespace === "type") {
                // 语言由榜单/索引基础集合施加；类型始终取全语言集合，避开官网不存在的语言专属类型文件。
                listLanguage = "all"
            }
            if (!tag || !listLanguage) return null
            const encodedTag = encodeURIComponent(tag)
            const url = area == null
                ? this.ltn + "/" + encodedTag + "-" + listLanguage + ".nozomi"
                : this.ltn + "/" + area + "/" + encodedTag + "-" + listLanguage + ".nozomi"
            return { url, offset: 0, length: null, term }
        }
        const result = await this.findPlain(query)
        if (result) result.term = term
        return result
    }

    async readAll(descriptor, term) {
        if (descriptor.length != null && descriptor.length <= 0) return new Uint8Array(0)
        const range = descriptor.length == null ? null : [descriptor.offset, descriptor.offset + descriptor.length - 1]
        const response = await this.bytes(descriptor.url, range, 3)
        if (response.status === 404) throw this.unknownTerm(term || descriptor.term || "unknown")
        if (response.status !== 200 && response.status !== 206) throw "Hitomi 列表请求失败（HTTP " + response.status + "）"
        let bytes = new Uint8Array(response.body)
        if (descriptor.length != null) {
            if (response.status === 200 && bytes.length > descriptor.length) bytes = bytes.slice(descriptor.offset, descriptor.offset + descriptor.length)
            if (bytes.length !== descriptor.length) throw "Hitomi 词条列表长度异常"
        }
        return bytes
    }

    async readPage(descriptor, page, term) {
        const pageBytes = Hitomi.pageSize * 4
        const start = descriptor.offset + (page - 1) * pageBytes
        let maxPage = descriptor.length == null
            ? this._maxPages.get(descriptor.url) || null
            : Math.max(1, Math.ceil(descriptor.length / pageBytes))
        if (descriptor.length != null && start >= descriptor.offset + descriptor.length) {
            return { ids: [], maxPage }
        }
        const end = descriptor.length == null ? start + pageBytes - 1 : Math.min(start + pageBytes, descriptor.offset + descriptor.length) - 1
        const response = await this.bytes(descriptor.url, [start, end], 3)
        if (response.status === 404) throw this.unknownTerm(term || descriptor.term || "unknown")
        if (response.status === 416) return { ids: [], maxPage: maxPage || this._maxPages.get(descriptor.url) || 1 }
        if (response.status !== 200 && response.status !== 206) throw "Hitomi 列表请求失败（HTTP " + response.status + "）"
        let bytes = new Uint8Array(response.body)
        if (response.status === 200 && bytes.length > end - start + 1) bytes = bytes.slice(start, end + 1)
        if (maxPage == null) {
            const contentRange = this.header(response, "content-range")
            const total = contentRange ? Number(String(contentRange).split("/").pop()) : NaN
            if (Number.isFinite(total) && total > 0) {
                maxPage = Math.max(1, Math.ceil(total / pageBytes))
                this._maxPages.set(descriptor.url, maxPage)
            } else maxPage = Math.max(page, Math.ceil((start + bytes.length) / pageBytes))
        }
        return { ids: this.parseIds(bytes), maxPage }
    }

    parseIds(bytes) {
        const count = Math.floor(bytes.length / 4)
        const ids = new Uint32Array(count)
        for (let i = 0; i < count; i++) ids[i] = Hitomi.u32(bytes, i * 4)
        return ids
    }

    static idSet(bytes) {
        const set = new Set()
        for (let i = 0; i + 3 < bytes.length; i += 4) set.add(Hitomi.u32(bytes, i))
        return set
    }

    shuffle(ids, seed) {
        if (ids.length < 2) return ids
        const digest = new Uint8Array(Convert.sha256(Convert.encodeUtf8(seed)))
        let state = Hitomi.u32(digest, 0)
        const next = () => {
            state = (state + 0x6D2B79F5) >>> 0
            let value = state
            value = Math.imul(value ^ (value >>> 15), value | 1)
            value ^= value + Math.imul(value ^ (value >>> 7), value | 61)
            return (value ^ (value >>> 14)) >>> 0
        }
        for (let i = ids.length - 1; i > 0; i--) {
            const j = next() % (i + 1)
            const swap = ids[i]
            ids[i] = ids[j]
            ids[j] = swap
        }
        return ids
    }

    // Random exploration reads only a small window of the annual index.
    // Shuffle windows without replacement, then permute the IDs within each.
    _windows = new Map()
    _pending = new Map()

    async together(key, load) {
        if (this._pending.has(key)) return this._pending.get(key)
        const pending = load()
        this._pending.set(key, pending)
        try { return await pending } finally { this._pending.delete(key) }
    }

    async randomPage(parsed, page) {
        const descriptor = this.nozomiList("random", parsed.language)
        const url = descriptor.url
        const size = Hitomi.pageSize
        const width = size * 32
        let state = this._windows.get(url)
        if (!state || state.seed !== parsed.seed) {
            let count = state && Date.now() - state.at < 60000 ? state.count : null
            let at = count ? state.at : Date.now()
            let full = null
            if (!count) {
                const probe = await this.bytes(url, [0, 3])
                if (probe.status === 416) return { ids: [], maxPage: 1 }
                if (probe.status === 200) {
                    full = new Uint8Array(probe.body)
                    count = Math.floor(full.length / 4)
                } else if (probe.status === 206) {
                    count = Math.floor(Number(String(this.header(probe, "content-range")).split("/").pop()) / 4)
                } else throw this.httpError("Hitomi 随机索引请求失败（HTTP " + probe.status + "）", probe.status)
                if (!Number.isSafeInteger(count) || count <= 0 || count > 50000000) throw "Hitomi 随机索引长度异常"
            }
            const n = Math.floor(count / width)
            const order = this.shuffle(Array.from({ length: n }, (_, i) => i), parsed.seed)
            if (count % width) order.push(n)
            state = { seed: parsed.seed, count, at, order, full }
            this._windows.set(url, state)
            if (this._windows.size > 3) this._windows.delete(this._windows.keys().next().value)
        }
        const maxPage = Math.ceil(state.count / size)
        if (page > maxPage) return { ids: [], maxPage }
        const start = (page - 1) * size
        const index = state.order[Math.floor(start / width)]
        if (state.index !== index) {
            const offset = index * width * 4
            const length = Math.min(width, state.count - index * width) * 4
            const bytes = state.full ? state.full.subarray(offset, offset + length)
                : await this.readAll({ url, offset, length })
            state.full = null
            state.ids = this.shuffle(this.parseIds(bytes), parsed.seed + "|" + index)
            state.index = index
        }
        return { ids: Array.from(state.ids.subarray(start % width, start % width + size)), maxPage }
    }

    async searchIds(parsed) {
        const key = JSON.stringify(parsed)
        const cached = this._lastSearch
        if (cached && cached.key === key && Date.now() - cached.at < 120000) return cached.ids
        return this.together("search:" + key, async () => {
            const ids = await this.computeIds(parsed)
            if (ids.length <= 2000000) this._lastSearch = { key, ids, at: Date.now() }
            return ids
        })
    }

    async computeIds(parsed) {
        const sortedNeeded = parsed.positive.length === 0 || parsed.sort !== "index" || parsed.language !== "all"
        const sortedBytes = sortedNeeded ? await this.readAll(this.nozomiList(parsed.sort, parsed.language)) : null
        const positiveBytes = await Promise.all(parsed.positive.map(async term => {
            const descriptor = await this.resolveTerm(term, parsed.language)
            if (!descriptor) throw this.unknownTerm(term)
            return await this.readAll(descriptor, term)
        }))
        const negativeBytes = await Promise.all(parsed.negative.map(async term => {
            const descriptor = await this.resolveTerm(term, parsed.language)
            if (!descriptor) throw this.unknownTerm(term)
            return await this.readAll(descriptor, term)
        }))

        let base
        let required
        if (sortedBytes) {
            base = sortedBytes
            required = positiveBytes
        } else if (positiveBytes.length) {
            base = positiveBytes[0]
            required = positiveBytes.slice(1)
        } else {
            base = new Uint8Array(0)
            required = []
        }
        const requiredSets = required.map(bytes => Hitomi.idSet(bytes))
        const excludedSets = negativeBytes.map(bytes => Hitomi.idSet(bytes))
        const count = Math.floor(base.length / 4)
        const result = new Uint32Array(count)
        let written = 0
        for (let i = 0; i < count; i++) {
            const id = Hitomi.u32(base, i * 4)
            let keep = true
            for (const set of requiredSets) {
                if (!set.has(id)) { keep = false; break }
            }
            if (!keep) continue
            for (const set of excludedSets) {
                if (set.has(id)) { keep = false; break }
            }
            if (keep) result[written++] = id
        }
        const ids = written === count ? result : result.slice(0, written)
        if (parsed.sort === "random") {
            const seed = parsed.seed || parsed.sort + "|" + parsed.language + "|" + parsed.positive.join("\u0001") + "|" + parsed.negative.join("\u0001")
            this.shuffle(ids, seed)
        }
        return ids
    }

    async mapLimit(items, limit, mapper) {
        const result = new Array(items.length)
        let next = 0
        const worker = async () => {
            while (true) {
                const index = next++
                if (index >= items.length) return
                result[index] = await mapper(items[index], index)
            }
        }
        const workers = []
        for (let i = 0; i < Math.min(limit, items.length); i++) workers.push(worker())
        await Promise.all(workers)
        return result
    }

    async list(keyword, page, f) {
        page = Math.max(1, Math.floor(Number(page) || 1))
        const parsed = this.buildTerms(keyword, f || {})
        const random = parsed.sort === "random"
        this._ensurePersistedGG()
        if (!this._gg || Date.now() - this._ggAt >= 60000) this.getGG(false).catch(() => {})
        if (random) {
            const key = JSON.stringify([parsed.language, parsed.positive, parsed.negative])
            if (page === 1 || !this._randomSeeds.has(key)) {
                this._randomSeeds.set(key, String(Date.now()) + "|" + String(Math.random()))
                while (this._randomSeeds.size > 16) this._randomSeeds.delete(this._randomSeeds.keys().next().value)
            }
            parsed.seed = this._randomSeeds.get(key)
        }
        const single = !random && parsed.negative.length === 0 &&
            (parsed.positive.length === 0 ||
                (parsed.positive.length === 1 && parsed.sort === "index" && parsed.language === "all"))
        let ids
        let maxPage
        if (random && !parsed.positive.length && !parsed.negative.length) {
            const result = await this.together("random:" + parsed.seed + ":" + page, () => this.randomPage(parsed, page))
            ids = result.ids
            maxPage = result.maxPage
        } else if (single) {
            let descriptor
            if (parsed.positive.length === 0) {
                descriptor = this.nozomiList(parsed.sort, parsed.language)
            } else {
                const term = parsed.positive[0]
                descriptor = await this.resolveTerm(term, parsed.language)
                if (!descriptor) throw this.unknownTerm(term)
            }
            const result = await this.readPage(descriptor, page, parsed.positive[0])
            ids = Array.from(result.ids)
            maxPage = result.maxPage
        } else {
            const result = await this.searchIds(parsed)
            const total = result.length
            maxPage = Math.max(1, Math.ceil(total / Hitomi.pageSize))
            const start = (page - 1) * Hitomi.pageSize
            ids = start >= total ? [] : Array.from(result.subarray(start, Math.min(start + Hitomi.pageSize, total)))
        }
        const comics = await this.mapLimit(ids, 12, async id => {
            try {
                return await this.comicFromId(id)
            } catch (error) {
                if (error && error.httpStatus === 404) return null
                throw error
            }
        })
        return { comics: comics.filter(Boolean), maxPage: Math.max(1, maxPage) }
    }

    normalizeId(id) {
        const key = String(id == null ? "" : id).trim()
        if (!/^\d+$/.test(key)) throw "无效的 Hitomi 作品 ID"
        return key
    }

    async getGallery(id) {
        const key = this.normalizeId(id)
        if (this._galleries.has(key)) return this._galleries.get(key)
        return this.together("gallery:" + key, () => this.fetchGallery(key))
    }

    async fetchGallery(key) {
        const response = await this.text(this.ltn + "/galleries/" + key + ".js", 2, true, true)
        if (response.status === 404) throw this.httpError("Hitomi 作品不存在或已下架", 404)
        if (response.status !== 200) throw "Hitomi 详情请求失败（HTTP " + response.status + "）"
        const text = String(response.body == null ? "" : response.body)
        const marker = "var galleryinfo = "
        const at = text.indexOf(marker)
        if (at < 0) throw "Hitomi 返回的作品详情格式异常"
        let data
        try {
            data = JSON.parse(text.slice(at + marker.length).trim().replace(/;+\s*$/, ""))
        } catch (_) {
            throw "Hitomi 返回的作品详情格式异常"
        }
        if (!data || !Array.isArray(data.files)) throw "Hitomi 返回的作品详情格式异常"
        this._galleries.set(key, data)
        if (this._galleries.size > 256) this._galleries.delete(this._galleries.keys().next().value)
        return data
    }

    static decodeHtml(text) {
        return String(text == null ? "" : text)
            .replace(/<[^>]+>/g, "")
            .replace(/&amp;/g, "&")
            .replace(/&lt;/g, "<")
            .replace(/&gt;/g, ">")
            .replace(/&quot;/g, '"')
            .replace(/&#39;|&#x27;/gi, "'")
            .replace(/&#(\d+);/g, (_, n) => String.fromCharCode(Number(n)))
            .replace(/&#x([0-9a-f]+);/gi, (_, h) => String.fromCharCode(parseInt(h, 16)))
            .trim()
    }

    static parseGalleryBlock(id, html) {
        const text = String(html == null ? "" : html)
        const titleMatch = text.match(/<h1\s+class=["']lillie["'][^>]*>[\s\S]*?<a[^>]*>([\s\S]*?)<\/a>/i)
        const hashMatch = text.match(/(?:webp|avif)(?:small)?bigtn\/[^/]+\/[^/]+\/([0-9a-f]{40,64})\.(?:webp|avif)/i)
        if (!titleMatch || !hashMatch) return null
        const title = Hitomi.decodeHtml(titleMatch[1])
        if (!title) return null
        const typeMatch = text.match(/\/type\/([a-z0-9]+)-all\.html/i)
        const type = typeMatch ? typeMatch[1].toLowerCase() : ""
        const langMatch = text.match(/<td>Language<\/td>\s*<td>\s*<a[^>]*>([\s\S]*?)<\/a>/i)
        const languageRaw = langMatch ? Hitomi.decodeHtml(langMatch[1]) : ""
        const tags = []
        const tagsBlock = text.match(/class=["']relatedtags["'][^>]*>([\s\S]*?)<\/td>/i)
        if (tagsBlock) {
            const re = /<a[^>]*>([\s\S]*?)<\/a>/gi
            let match
            while ((match = re.exec(tagsBlock[1])) !== null) {
                const raw = Hitomi.decodeHtml(match[1])
                if (!raw) continue
                const gender = /\s*([♀♂])\s*$/.exec(raw)
                const base = gender ? raw.slice(0, gender.index).trim() : raw
                const label = Hitomi.pretty(base) + (gender ? " " + gender[1] : "")
                if (label && !tags.includes(label)) tags.push(label)
            }
        }
        return {
            id: String(id),
            title,
            hash: hashMatch[1].toLowerCase(),
            type,
            languageLabel: languageRaw,
            tags,
        }
    }

    async getGalleryBlock(id) {
        const key = this.normalizeId(id)
        if (this._blocks.has(key)) return this._blocks.get(key)
        return this.together("block:" + key, () => this.fetchBlock(key))
    }

    async fetchBlock(key) {
        const response = await this.text(this.ltn + "/galleryblock/" + key + ".html", 2, true, true)
        if (response.status === 404) throw this.httpError("Hitomi 作品不存在或已下架", 404)
        if (response.status === 429 || response.status === 403) throw this.httpError("Hitomi 访问受限（HTTP " + response.status + "）", response.status)
        if (response.status !== 200) return null
        const parsed = Hitomi.parseGalleryBlock(key, response.body)
        if (!parsed) return null
        this._blocks.set(key, parsed)
        if (this._blocks.size > 512) this._blocks.delete(this._blocks.keys().next().value)
        return parsed
    }

    _ensurePersistedGG() {
        if (this._ggLoaded) return
        this._ggLoaded = true
        try {
            const saved = this.loadData("ggCache")
            if (saved && typeof saved === "object" && saved.commonId && Array.isArray(saved.cases)) {
                this._gg = {
                    defaultOffset: Number(saved.defaultOffset),
                    breakOffset: Number(saved.breakOffset),
                    cases: new Set(saved.cases.map(Number)),
                    commonId: String(saved.commonId),
                }
                this._ggAt = Number(saved.at) || 0
            }
        } catch (_) { /* 兼容无持久化存储的离线测试环境。 */ }
    }

    async getGG(force = false) {
        this._ensurePersistedGG()
        const age = Date.now() - this._ggAt
        if (this._gg && !force && age < 60000) return this._gg
        if (!this._ggTask) {
            const pending = (async () => {
                const response = await this.text(this.ltn + "/gg.js", 2, true, false)
                if (response.status !== 200) throw "Hitomi 图片配置请求失败（HTTP " + response.status + "）"
                const text = String(response.body == null ? "" : response.body)
                const defaultMatch = text.match(/var o = (\d)/)
                const breakMatch = text.match(/o = (\d+); break;/)
                const commonMatch = text.match(/b: '([^']+)'/)
                if (!defaultMatch || !commonMatch) throw "Hitomi 图片配置格式异常"
                const gg = {
                    defaultOffset: Number(defaultMatch[1]),
                    breakOffset: breakMatch ? Number(breakMatch[1]) : Number(defaultMatch[1]),
                    cases: new Set(),
                    commonId: commonMatch[1],
                }
                const re = /case (\d+):/g
                let match
                while ((match = re.exec(text)) !== null) gg.cases.add(Number(match[1]))
                this._gg = gg
                this._ggAt = Date.now()
                try {
                    this.saveData("ggCache", {
                        defaultOffset: gg.defaultOffset,
                        breakOffset: gg.breakOffset,
                        commonId: gg.commonId,
                        cases: Array.from(gg.cases),
                        at: this._ggAt,
                    })
                } catch (_) { /* 忽略持久化异常。 */ }
                return gg
            })()
            this._ggTask = pending
            pending.then(() => { if (this._ggTask === pending) this._ggTask = null }, () => { if (this._ggTask === pending) this._ggTask = null })
        }
        // 冷启动有 10 分钟内持久化缓存时直接先返回，避免首页首屏干等 gg.js。
        if (this._gg && !force && age < 600000) return this._gg
        return this._ggTask
    }

    async imageUrl(hash, thumbnail) {
        return this.fileUrl(hash, thumbnail, await this.getGG())
    }

    fileUrl(hash, thumbnail, gg) {
        if (!hash || typeof hash !== "string") throw "Hitomi 图片哈希异常"
        const match = /(..)(.)$/.exec(hash)
        if (!match) throw "Hitomi 图片哈希异常"
        const imageId = parseInt(match[2] + match[1], 16)
        const offset = gg.cases.has(imageId) ? gg.breakOffset : gg.defaultOffset
        if (thumbnail) {
            const letter = String.fromCharCode(97 + offset)
            return "https://" + letter + "tn." + this.cdn + "/webpbigtn/" + hash.slice(-1) + "/" + hash.slice(-3, -1) + "/" + hash + ".webp"
        }
        return "https://w" + (offset + 1) + "." + this.cdn + "/" + gg.commonId + imageId + "/" + hash + ".webp"
    }

    static pretty(value) {
        let out = ""
        let capitalize = true
        for (const char of String(value == null ? "" : value)) {
            out += capitalize ? char.toUpperCase() : char.toLowerCase()
            capitalize = /\s/.test(char)
        }
        return out
    }

    static detailTags(groups, ...keys) {
        const tags = keys.flatMap(key => groups[key] || [])
        const extra = Hitomi.filterTags(tags).slice(tags.length)
        return extra.length ? { ...groups, "同义标签": extra } : groups
    }

    groupsFor(gallery) {
        const groups = {}
        const push = (label, value) => {
            if (typeof value !== "string") return
            const text = Hitomi.pretty(value)
            if (!text) return
            if (!groups[label]) groups[label] = []
            if (!groups[label].includes(text)) groups[label].push(text)
        }
        for (const item of Array.isArray(gallery.tags) ? gallery.tags : []) {
            if (!item || typeof item.tag !== "string") continue
            const suffix = item.female === "1" || item.female === 1 ? " ♀" : item.male === "1" || item.male === 1 ? " ♂" : ""
            push("标签", item.tag)
            if (suffix && groups["标签"] && groups["标签"].length) groups["标签"][groups["标签"].length - 1] += suffix
        }
        for (const item of Array.isArray(gallery.artists) ? gallery.artists : []) if (item) push("作者", item.artist)
        for (const item of Array.isArray(gallery.groups) ? gallery.groups : []) if (item) push("社团", item.group)
        for (const item of Array.isArray(gallery.parodys) ? gallery.parodys : []) if (item) push("原作", item.parody)
        for (const item of Array.isArray(gallery.characters) ? gallery.characters : []) if (item) push("角色", item.character)
        if (gallery.type) groups["类型"] = [Hitomi.typeLabels[gallery.type] || Hitomi.pretty(gallery.type)]
        if (gallery.language) groups["语言"] = [Hitomi.languageLabels[gallery.language] || Hitomi.pretty(gallery.language)]
        return groups
    }

    async comicFromId(id) {
        if (!this._galleries.has(String(id))) {
            try {
                const block = await this.getGalleryBlock(id)
                if (block && block.hash) {
                    const cover = await this.imageUrl(block.hash, true)
                    const subtitle = [
                        Hitomi.typeLabels[block.type] || (block.type ? Hitomi.pretty(block.type) : ""),
                        block.languageLabel || "",
                    ].filter(Boolean).join(" · ")
                    return new Comic({
                        id: String(id),
                        title: block.title,
                        cover,
                        subtitle,
                        tags: Hitomi.filterTags(block.tags || []),
                    })
                }
            } catch (error) {
                if (error && error.httpStatus) throw error
                // galleryblock 异常时自动回落到完整 galleries/{id}.js
            }
        }
        const gallery = await this.getGallery(id)
        const groups = this.groupsFor(gallery)
        const first = Array.isArray(gallery.files) && gallery.files[0]
        const cover = first && first.hash ? await this.imageUrl(first.hash, true) : ""
        const subtitle = [
            Hitomi.typeLabels[gallery.type] || "",
            Hitomi.languageLabels[gallery.language] || "",
            gallery.files.length ? gallery.files.length + " 页" : "",
        ].filter(Boolean).join(" · ")
        return new Comic({
            id: String(id),
            title: gallery.title || gallery.japaneseTitle || ("Hitomi " + id),
            cover,
            subtitle,
            tags: Hitomi.filterTags(groups["标签"] || []),
        })
    }

    async detail(id) {
        const key = this.normalizeId(id)
        const [gallery, gg] = await Promise.all([this.getGallery(key), this.getGG()])
        const groups = this.groupsFor(gallery)
        const first = gallery.files[0]
        const cover = first && first.hash ? this.fileUrl(first.hash, true, gg) : ""
        const title = gallery.title || gallery.japaneseTitle || ("Hitomi " + key)
        const description = []
        if (gallery.japaneseTitle && gallery.japaneseTitle !== title) description.push("别名：" + gallery.japaneseTitle)
        const stats = []
        if (gallery.type) stats.push("类型：" + (Hitomi.typeLabels[gallery.type] || gallery.type))
        if (gallery.language) stats.push("语言：" + (Hitomi.languageLabels[gallery.language] || gallery.language))
        if (gallery.files.length) stats.push("页数：" + gallery.files.length)
        if (gallery.date) stats.push("日期：" + gallery.date)
        if (stats.length) description.push(stats.join(" · "))
        const dateMatch = String(gallery.date || "").match(/^\d{4}-\d{2}-\d{2}/)
        return new ComicDetails({
            title,
            subtitle: [...(groups["作者"] || []), ...(groups["社团"] || [])].join("、"),
            cover,
            description: description.join("\n"),
            tags: Hitomi.detailTags(groups, "标签"),
            updateTime: dateMatch ? dateMatch[0] : undefined,
            chapters: { "单话": { [key]: "全一话" } },
        })
    }

    async pages(id, ep) {
        const key = this.normalizeId(id)
        const [gallery, gg] = await Promise.all([this.getGallery(key), this.getGG()])
        const images = []
        for (const file of gallery.files) {
            if (!file || !file.hash) continue
            images.push(this.fileUrl(file.hash, false, gg))
        }
        if (!images.length) throw "该作品没有可读图片"
        return { images }
    }

    comic = {
        loadInfo: id => this.detail(id),
        loadEp: (id, ep) => this.pages(id, ep),
        onImageLoad: url => {
            const headers = { Referer: this.site + "/", Accept: "image/webp,image/*,*/*;q=0.8" }
            const file = /\/([0-9a-f]{32,})\.webp$/i.exec(url)
            if (!file) return { url, headers }
            // A long reading session may outlive the image routing table.
            const current = this._gg ? this.fileUrl(file[1], false, this._gg) : url
            return { url: current, headers, onLoadFailed: async () => {
                const gg = await this.getGG(Date.now() - this._ggAt > 60000)
                const next = this.fileUrl(file[1], false, gg)
                return next === current ? null : { url: next, headers }
            } }
        },
        onThumbnailLoad: url => ({ url, headers: { Referer: this.site + "/", Accept: "image/webp,image/*,*/*;q=0.8" } }),
        link: {
            domains: ["hitomi.la", "www.hitomi.la"],
            linkToId: link => {
                const match = String(link || "").match(/^https?:\/\/(?:www\.)?hitomi\.la\/(?:galleries|reader|doujinshi|manga|artistcg|gamecg|imageset|anime)\/(\d+)\.html(?:[?#].*)?$/i)
                return match ? match[1] : null
            },
        },
        onClickTag: (namespace, tag) => {
            const fields = {
                "标签": "tag", "同义标签": "tag", "作者": "artist", "社团": "group",
                "原作": "series", "角色": "character",
            }
            if (fields[namespace]) {
                const shown = String(tag || "")
                let field = fields[namespace]
                if (field === "tag" && /♀\s*$/.test(shown)) field = "female"
                else if (field === "tag" && /♂\s*$/.test(shown)) field = "male"
                const raw = shown.replace(/\s*[♀♂]\s*$/, "").trim().toLowerCase().replace(/\s+/g, "_")
                return { action: "search", keyword: field + ":" + raw }
            }
            if (namespace === "类型") {
                const row = Hitomi.types.find(r => r[1] === tag || r[0] === String(tag).toLowerCase())
                if (row && row[0] !== "all") return { action: "search", keyword: "type:" + row[0] }
            }
            if (namespace === "语言") {
                const row = Hitomi.languages.find(r => r[1] === tag || r[0] === String(tag).toLowerCase())
                if (row && row[0] !== "all") return { action: "search", keyword: "language:" + row[0] }
            }
            if (namespace === "排序") {
                const row = Hitomi.sorts.find(r => r[1] === tag || r[0] === String(tag).toLowerCase())
                if (row) return { action: "category", keyword: tag, param: "sort:" + row[0] }
            }
            return { action: "search", keyword: String(tag || "") }
        },
    }
}
