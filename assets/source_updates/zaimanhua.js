class Zaimanhua extends ComicSource {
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

  name = "再漫画";
  key = "zaimanhua";
  version = "1.0.9";
  minAppVersion = "1.0.0";
  url =
    "https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/zaimanhua.js";

  // API 主域名被污染时，用 account-api 的 SNI 证书 + Host 指向 v4api；
  // 匿名 GET 可用 HTTP IP + Host 回退，登录态请求绝不明文发送。
  static API_HOST = "v4api.zaimanhua.com";
  static API_SNI = "account-api.zaimanhua.com";
  static API_IPS = ["180.184.48.126"];
  static IMAGE_HOST = "images.zaimanhua.com";
  static IMAGE_IPS = [
    "183.240.229.126",
    "183.240.229.135",
    "111.123.41.103",
    "111.123.41.102",
  ];
  static IP_TTL = 1800000;

  // 新版网页 /api/v1 的筛选项（来自 filter_type 实测）
  // 官网当前「热门人气」(sortType=1) 服务端返回 comicList:null，去真站核对也为空，故不提供该空选项。
  // 官网分榜的 theme 不是书库题材 ID。分榜与普通人气、点击互斥。
  static RANK_GROUPS = [
    "a3262-少年", "a3263-少女", "a3264-青年",
    "t1-搞笑", "t2-科幻", "t3-魔法", "t4-热血", "t5-冒险",
  ];
  static SORTS = { "0": "更新时间" };
  static THEMES = {
    "0": "全部",
    "1": "冒险",
    "2": "搞笑",
    "3": "格斗",
    "4": "科幻",
    "5": "爱情",
    "6": "侦探",
    "7": "竞技",
    "8": "魔法",
    "9": "校园",
    "11": "百合",
    "13": "耽美",
    "14": "历史",
    "15": "战争",
    "16": "宅系",
    "17": "治愈",
    "18": "仙侠",
    "19": "武侠",
    "20": "职场",
    "21": "神鬼",
    "22": "奇幻",
    "23": "生活",
    "24": "其他",
  };
  static AUDIENCES = {
    "0": "全部",
    "3262": "少年",
    "3263": "少女",
    "3264": "青年",
  };
  static STATUSES = { "0": "全部", "1": "连载", "2": "完结" };
  static CATES = { "0": "全部", "1": "故事漫画", "2": "四格多格" };
  static FIRST_LETTERS = {
    all: "全部",
    a: "A",
    b: "B",
    c: "C",
    d: "D",
    e: "E",
    f: "F",
    g: "G",
    h: "H",
    i: "I",
    j: "J",
    k: "K",
    l: "L",
    m: "M",
    n: "N",
    o: "O",
    p: "P",
    q: "Q",
    r: "R",
    s: "S",
    t: "T",
    u: "U",
    v: "V",
    w: "W",
    x: "X",
    y: "Y",
    z: "Z",
    num: "0~9",
  };

  static toOptions(map) {
    return Object.keys(map).map((key) => `${key}-${map[key]}`);
  }

  static firstLetterValue(value) {
    if (!value || value === "all") return "";
    return value === "num" ? "9" : value;
  }

  init() {
    this.ensureCache();
  }

  ensureCache() {
    if (!this.ipCache) this.ipCache = {};
    if (!this.ipResolving) this.ipResolving = {};
  }

  getToken() {
    try {
      return this.loadData("token") || "";
    } catch (e) {
      return "";
    }
  }

  // ---------- DNS 抗污染：DoH 刷新 + 种子 IP ----------

  static mergeIps(primary, extra) {
    const out = [];
    const add = (ip) => {
      if (ip && out.indexOf(ip) === -1) out.push(ip);
    };
    (primary || []).forEach(add);
    (extra || []).forEach(add);
    return out;
  }

  async dohLookup(host) {
    try {
      const url = `https://doh.pub/dns-query?name=${encodeURIComponent(host)}&type=A`;
      const res = await Network.get(url, { accept: "application/dns-json" });
      if (res.status !== 200) return [];
      const json = JSON.parse(res.body);
      const answers = (json && json.Answer) || [];
      const ips = [];
      for (const answer of answers) {
        if (Number(answer.type) !== 1) continue;
        const ip = String(answer.data || "");
        if (
          /^\d{1,3}(\.\d{1,3}){3}$/.test(ip) &&
          ip.split(".").every((part) => Number(part) <= 255) &&
          ips.indexOf(ip) === -1
        ) {
          ips.push(ip);
        }
      }
      return ips;
    } catch (e) {
      return [];
    }
  }

  refreshIps(host, force) {
    this.ensureCache();
    const entry = this.ipCache[host];
    if (!force && entry && Date.now() - entry.ts < Zaimanhua.IP_TTL) {
      return Promise.resolve(entry.ips.slice());
    }
    if (this.ipResolving[host]) return this.ipResolving[host].promise;
    const holder = {};
    const task = this.dohLookup(host)
      .then((ips) => {
        if (ips.length) this.ipCache[host] = { ips, ts: Date.now() };
        return ips;
      })
      .catch(() => [])
      .then((ips) => {
        if (this.ipResolving[host] === holder) delete this.ipResolving[host];
        return ips;
      });
    holder.promise = task;
    this.ipResolving[host] = holder;
    return task;
  }

  // 同步拿当前可用 IP（必要时后台刷新），供图片首包立即可用
  cachedIps(host, seeds) {
    this.ensureCache();
    const entry = this.ipCache[host];
    const ips = Zaimanhua.mergeIps(entry && entry.ips, seeds);
    if (!entry || Date.now() - entry.ts >= Zaimanhua.IP_TTL) {
      this.refreshIps(host, false).catch(() => {});
    }
    return ips;
  }

  async getIps(host, seeds, force) {
    this.ensureCache();
    const entry = this.ipCache[host];
    if (
      !force &&
      entry &&
      entry.ips &&
      entry.ips.length &&
      Date.now() - entry.ts < Zaimanhua.IP_TTL
    ) {
      return Zaimanhua.mergeIps(entry.ips, seeds);
    }
    let fresh = [];
    try {
      fresh = await this.refreshIps(host, !!force);
    } catch (e) {
      fresh = [];
    }
    if (fresh && fresh.length) return Zaimanhua.mergeIps(fresh, seeds);
    if (entry && entry.ips && entry.ips.length) {
      return Zaimanhua.mergeIps(entry.ips, seeds);
    }
    return (seeds || []).slice();
  }

  // ---------- API 传输 ----------

  baseApiHeaders() {
    return {
      "User-Agent":
        "Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36",
      "Accept": "application/json, text/plain, */*",
      "Accept-Language": "zh-CN,zh;q=0.9",
      "Referer": "https://manhua.zaimanhua.com/",
      "Platform": "pc",
    };
  }

  buildQuery(params) {
    const parts = [];
    Object.keys(params || {}).forEach((key) => {
      const value = params[key];
      if (value === null || value === undefined) return;
      parts.push(`${encodeURIComponent(key)}=${encodeURIComponent(String(value))}`);
    });
    return parts.join("&");
  }

  commonParams() {
    return {
      channel: "pc",
      app_name: "zmh",
      version: "1.0.0",
      timestamp: Date.now(),
      uid: "0",
    };
  }

  async apiRequest(path, query, method, body, extraHeaders, needAuth) {
    this.ensureCache();
    const queryString = query ? this.buildQuery(query) : "";
    const suffix = path + (queryString ? "?" + queryString : "");
    const token = this.getToken();
    if (needAuth && !token) throw new Error("请先登录");
    const makeHeaders = (hostHeader, withToken) => {
      const headers = this.baseApiHeaders();
      if (hostHeader) headers["Host"] = hostHeader;
      if (withToken && token) headers["Authorization"] = "Bearer " + token;
      if (extraHeaders) Object.assign(headers, extraHeaders);
      return headers;
    };
    const send = async (url, headers) => {
      const res =
        method === "POST"
          ? await Network.post(url, headers, body || "")
          : await Network.get(url, headers);
      if (res.status === 401) throw new Error("登录失效");
      if (res.status !== 200) throw new Error(`请求失败: ${res.status}`);
      const text = String(res.body || "").trim();
      if (!text.startsWith("{")) throw new Error("接口返回异常");
      return res;
    };

    const errors = [];
    const attempt = async (url, headers) => {
      try {
        return await send(url, headers);
      } catch (e) {
        if (String(e && e.message).includes("登录失效")) throw e;
        errors.push(e);
        return null;
      }
    };

    // 登录态写入必须走 HTTPS：account-api 的证书 + Host 指向 v4api
    if (needAuth) {
      let res = await attempt(
        `https://${Zaimanhua.API_SNI}${suffix}`,
        makeHeaders(Zaimanhua.API_HOST, true)
      );
      if (res) return res;
      res = await attempt(
        `https://${Zaimanhua.API_HOST}${suffix}`,
        makeHeaders(null, true)
      );
      if (res) return res;
      throw errors[errors.length - 1] || new Error("网络请求失败");
    }

    // 公开读取先走 HTTP IP + Host，绕开被污染的 DNS 与慢速 SNI 路由
    const tried = {};
    const tryIps = async (ips) => {
      for (const ip of ips || []) {
        if (!ip || tried[ip]) continue;
        tried[ip] = true;
        const res = await attempt(
          `http://${ip}${suffix}`,
          makeHeaders(Zaimanhua.API_HOST, false)
        );
        if (res) return res;
      }
      return null;
    };
    let res = await tryIps(
      this.cachedIps(Zaimanhua.API_HOST, Zaimanhua.API_IPS)
    );
    if (res) return res;
    let moreIps = [];
    try {
      moreIps = await this.getIps(
        Zaimanhua.API_HOST,
        Zaimanhua.API_IPS,
        true
      );
    } catch (e) {
      moreIps = [];
    }
    res = await tryIps(moreIps);
    if (res) return res;

    // 再回退到 HTTPS（SNI 证书 + Host，最后才直连 v4api 域名）
    res = await attempt(
      `https://${Zaimanhua.API_SNI}${suffix}`,
      makeHeaders(Zaimanhua.API_HOST, false)
    );
    if (res) return res;
    res = await attempt(
      `https://${Zaimanhua.API_HOST}${suffix}`,
      makeHeaders(null, false)
    );
    if (res) return res;
    throw errors[errors.length - 1] || new Error("网络请求失败");
  }

  async apiJson(path, query, method, body, extraHeaders, needAuth) {
    const res = await this.apiRequest(
      path,
      query,
      method || "GET",
      body,
      extraHeaders,
      needAuth
    );
    let json;
    try {
      json = JSON.parse(res.body);
    } catch (e) {
      throw new Error("数据解析失败");
    }
    if (!json || (json.errno !== 0 && json.errno !== "0")) {
      throw new Error(
        (json && (json.errmsg || json.msg)) || "接口请求失败"
      );
    }
    return json.data;
  }

  newGet(path, params) {
    return this.apiJson(
      `/api/v1/${path}`,
      Object.assign({}, this.commonParams(), params || {}),
      "GET"
    );
  }

  oldGet(path, params, needAuth) {
    return this.apiJson(
      `/app/v1/${path}`,
      params || {},
      "GET",
      undefined,
      undefined,
      needAuth
    );
  }

  // ---------- 账户管理 ----------

  account = {
    login: async (username, password) => {
      try {
        const encryptedPwd = Convert.hexEncode(
          Convert.md5(Convert.encodeUtf8(password))
        );
        const res = await Network.post(
          "https://account-api.zaimanhua.com/v1/login/passwd",
          {
            "Content-Type": "application/x-www-form-urlencoded;charset=utf-8",
            "User-Agent": "Mozilla/5.0 (Linux; Android 10; Mobile)",
          },
          `username=${encodeURIComponent(
            username
          )}&passwd=${encryptedPwd}`
        );
        if (res.status !== 200) throw new Error(`请求失败: ${res.status}`);
        const data = JSON.parse(res.body);
        if (data.errno !== 0) throw new Error(data.errmsg || "登录失败");
        const token = data.data && data.data.user && data.data.user.token;
        if (!token) throw new Error("登录响应缺少 token");
        this.saveData("token", token);
        return true;
      } catch (e) {
        UI.showMessage(`登录失败: ${e.message}`);
        throw e;
      }
    },
    logout: () => {
      this.deleteData("token");
    },
  };

  // ---------- 漫画解析 ----------

  parseComic(comic) {
    const safeString = (value) =>
      value !== null && value !== undefined ? String(value).trim() : "";
    const rawId = [comic.comic_id, comic.id].find(
      (value) =>
        value !== null &&
        value !== undefined &&
        String(value) !== "" &&
        String(value) !== "0"
    );
    const tags = [];
    const addTag = (value) => {
      const text = safeString(value);
      if (text && tags.indexOf(text) === -1) tags.push(text);
    };
    addTag(comic.status);
    safeString(comic.types)
      .split(/[\/,，]/)
      .forEach(addTag);
    const description =
      [comic.description, comic.last_update_chapter_name, comic.last_name].find(
        (text) => text
      ) || "";
    return {
      id: safeString(rawId),
      title: comic.title || comic.name || "",
      subTitle: comic.authors || "",
      cover: comic.cover || "",
      tags: Zaimanhua.filterTags(tags),
      description,
    };
  }

  // ---------- 发现页（新版 filter） ----------

  explore = [
    {
      title: "再漫画 更新",
      type: "multiPageComicList",
      optionList: [
        {
          label: "排序",
          type: "select",
          options: Zaimanhua.toOptions(Zaimanhua.SORTS),
        },
        {
          label: "分类",
          type: "select",
          options: Zaimanhua.toOptions(Zaimanhua.CATES),
        },
        {
          label: "题材",
          type: "select",
          options: Zaimanhua.toOptions(Zaimanhua.THEMES),
        },
        {
          label: "受众",
          type: "select",
          options: Zaimanhua.toOptions(Zaimanhua.AUDIENCES),
        },
        {
          label: "状态",
          type: "select",
          options: Zaimanhua.toOptions(Zaimanhua.STATUSES),
        },
        {
          label: "字母",
          type: "select",
          options: Zaimanhua.toOptions(Zaimanhua.FIRST_LETTERS),
        },
          { label: "榜单", type: "select", options: ["-不启用", "11-周人气榜", "12-周点击榜", "21-月人气榜", "22-月点击榜", "31-总人气榜", "32-总点击榜"] },
          { label: "人气分榜", type: "select", options: ["0-全部", ...Zaimanhua.RANK_GROUPS] },
      ],
      load: async (page, options, filters) => {
        const rank = filters?.["榜单"] ?? options?.[6] ?? "";
        if (/^[123][12]$/.test(rank)) {
          const sub = filters?.["人气分榜"] ?? options?.[7] ?? "0";
          const group = rank[1] === "1" && Zaimanhua.RANK_GROUPS.some(o => o.split("-")[0] === sub) ? sub : rank[1];
          return this.categoryComics.load("排行", rank[0], [group], page);
        }
        options = options || [];
        const firstLetter = Zaimanhua.firstLetterValue(options[5]);
        const params = {
          sortType: "0",
          cate: options[1] || "0",
          theme: options[2] || "0",
          audience: options[3] || "0",
          status: options[4] || "0",
          firstLetter,
          page,
          size: 20,
        };
        const data = await this.newGet("comic1/filter", params);
        const list = (data && data.comicList) || [];
        return {
          comics: list.map((item) => this.parseComic(item)),
          maxPage: Math.ceil(((data && data.totalNum) || 0) / 20),
        };
      },
    },
  ];

  // ---------- 分类 / 排行榜 ----------

  category = {
    title: "再漫画",
    parts: [
      {
        name: "排行榜",
        type: "fixed",
        categories: ["周排行", "月排行", "总排行"],
        itemType: "category",
        categoryParams: ["1", "2", "3"],
      },
      {
        name: "分类",
        type: "fixed",
        categories: Object.values(Zaimanhua.THEMES),
        categoryParams: Object.keys(Zaimanhua.THEMES),
        itemType: "category",
      },
    ],
  };

  categoryComics = {
    load: async (category, param, options, page) => {
      options = options || [];
      if (category.includes("排行")) {
        const key = String(options[0] || "1");
        const sub = Zaimanhua.RANK_GROUPS.some(o => o.split("-")[0] === key);
        const data = await this.newGet("comic1/rank_list", {
          page,
          size: 20,
          duration: param || "1",
          cate: sub ? "0" : (key === "2" ? "2" : "1"),
          tag: sub && key.startsWith("a") ? key.slice(1) : "0",
          theme: sub && key.startsWith("t") ? key.slice(1) : "0",
        });
        return {
          comics: ((data && data.list) || []).map((item) =>
            this.parseComic(item)
          ),
          maxPage: Math.ceil(((data && data.totalNum) || 0) / 20),
        };
      }
      const firstLetter = Zaimanhua.firstLetterValue(options[4]);
      const params = {
        sortType: "0",
        cate: options[1] || "0",
        audience: options[2] || "0",
        status: options[3] || "0",
        theme: param || "0",
        firstLetter,
        page,
        size: 20,
      };
      const data = await this.newGet("comic1/filter", params);
      return {
        comics: ((data && data.comicList) || []).map((item) =>
          this.parseComic(item)
        ),
        maxPage: Math.ceil(((data && data.totalNum) || 0) / 20),
      };
    },
    optionList: [
      {
        label: "排序",
        options: Zaimanhua.toOptions(Zaimanhua.SORTS),
        showWhen: Object.values(Zaimanhua.THEMES),
      },
      {
        label: "分类",
        options: Zaimanhua.toOptions(Zaimanhua.CATES),
        showWhen: Object.values(Zaimanhua.THEMES),
      },
      {
        label: "受众",
        options: Zaimanhua.toOptions(Zaimanhua.AUDIENCES),
        showWhen: Object.values(Zaimanhua.THEMES),
      },
      {
        label: "状态",
        options: Zaimanhua.toOptions(Zaimanhua.STATUSES),
        showWhen: Object.values(Zaimanhua.THEMES),
      },
      {
        label: "字母",
        options: Zaimanhua.toOptions(Zaimanhua.FIRST_LETTERS),
        showWhen: Object.values(Zaimanhua.THEMES),
      },
      {
        // 新版 rank_list 的 cate=3/4/5 实测无有效条目，只保留有数据的两个榜单
        label: "榜单",
        options: ["1-人气榜", "2-点击榜", ...Zaimanhua.RANK_GROUPS.map(x => x + "人气榜")],
        showWhen: ["周排行", "月排行", "总排行"],
      },
    ],
  };

  // ---------- 搜索（旧接口仍然可用） ----------

  search = {
    load: async (keyword, options, page) => {
      const data = await this.oldGet("search/index", {
        keyword,
        page,
        sort: 0,
        size: 20,
      });
      const list = (data && data.list) || [];
      return { comics: list.map((item) => this.parseComic(item)) };
    },
    optionList: [],
  };

  // ---------- 收藏 ----------

  favorites = {
    multiFolder: false,
    addOrDelFavorite: async (comicId, folderId, isAdding) => {
      const action = isAdding ? "add" : "del";
      await this.oldGet(`comic/sub/${action}`, { comic_id: comicId }, true);
      return "ok";
    },
    loadComics: async (page) => {
      if (!this.getToken()) return { comics: [], maxPage: 0 };
      try {
        const data = await this.oldGet(
          "comic/sub/list",
          {
            status: 0,
            page,
            size: 20,
          },
          true
        );
        return {
          comics: ((data && data.subList) || []).map((item) =>
            this.parseComic(item)
          ),
          maxPage: Math.ceil(((data && data.total) || 0) / 20),
        };
      } catch (e) {
        console.error("加载收藏失败:", e);
        return { comics: [], maxPage: null };
      }
    },
  };

  formatTimestamp(ts) {
    const date = new Date((Number(ts) || 0) * 1000);
    return date.toISOString().split("T")[0];
  }

  tagNames(list) {
    return (list || [])
      .map((tag) => {
        if (typeof tag === "string") return tag;
        if (!tag) return "";
        return tag.tag_name || tag.tagName || tag.name || tag.tag || "";
      })
      .filter((name) => name);
  }

  hasChapters(groups) {
    return (
      Array.isArray(groups) &&
      groups.some(
        (group) =>
          group && Array.isArray(group.data) && group.data.length > 0
      )
    );
  }

  chapterNumber(title) {
    const match = String(title || "").match(/(\d+(?:\.\d+)?)/);
    return match ? parseFloat(match[1]) : null;
  }

  processChapters(groups, legacy) {
    const result = new Map();
    (groups || []).forEach((group) => {
      const groupTitle = group.title || "默认";
      const raw = Array.isArray(group.data) ? group.data : [];
      const ordered = raw
        .map((chapter, index) => ({ chapter, index }))
        .sort((a, b) => {
          const oa = Number(a.chapter.chapter_order);
          const ob = Number(b.chapter.chapter_order);
          const aOk = Number.isFinite(oa);
          const bOk = Number.isFinite(ob);
          if (aOk && bOk && oa !== ob) return oa - ob;
          if (aOk !== bOk) return aOk ? -1 : 1;
          const na = this.chapterNumber(
            a.chapter.chapter_title || a.chapter.chapter_name
          );
          const nb = this.chapterNumber(
            b.chapter.chapter_title || b.chapter.chapter_name
          );
          if (na !== null && nb !== null && na !== nb) return na - nb;
          return a.index - b.index;
        })
        .map((item) => item.chapter);
      const chapters = ordered.map((chapter) => {
        let name = chapter.chapter_title || chapter.chapter_name || "";
        // 旧接口的 chapter_title 形如 "21话"，新版已改为完整标题，不能再套这个改写
        if (legacy) {
          name = String(name).replace(
            /^(?:连载版?)?(\d+\.?\d*)([话卷])?$/,
            (_, n, t) => `第${n}${t || "话"}`
          );
        }
        return [String(chapter.chapter_id), name];
      });
      result.set(groupTitle, new Map(chapters));
    });
    return result;
  }

  detailFromNew(data) {
    const info = data && data.comicInfo;
    if (!info) throw new Error("详情数据为空");
    const groups = info.chapterList || [];
    if (!this.hasChapters(groups)) throw new Error("详情缺少章节");
    return {
      title: info.title || "",
      cover: info.cover || "",
      description: info.description || "",
      tags: Zaimanhua.detailTags({
        "作者": this.tagNames(info.authorsTagList),
        "状态": [
          ...this.tagNames(info.statusTagList),
          info.lastUpdateChapterName,
        ].filter(Boolean),
        "标签": [
          ...this.tagNames(info.themeTagList),
          ...this.tagNames(info.cateTagList),
          ...this.tagNames(info.zoneTagList),
        ],
      }, "标签"),
      updateTime: this.formatTimestamp(info.lastUpdateTime),
      chapters: this.processChapters(groups, false),
    };
  }

  detailFromOld(data) {
    const info = data && data.data;
    if (!info) throw new Error("详情数据为空");
    const groups = info.chapters || [];
    if (!this.hasChapters(groups)) throw new Error("详情缺少章节");
    return {
      title: info.title || "",
      cover: info.cover || "",
      description: info.description || "",
      tags: Zaimanhua.detailTags({
        "作者": this.tagNames(info.authors),
        "状态": [
          ...this.tagNames(info.status),
          info.last_update_chapter_name,
        ].filter(Boolean),
        "标签": this.tagNames(info.types),
      }, "标签"),
      updateTime: this.formatTimestamp(info.last_updatetime),
      chapters: this.processChapters(groups, true),
    };
  }

  async getFavoriteStatus(id) {
    if (!this.getToken()) return false;
    const data = await this.oldGet(
      "comic/sub/checkIsSub",
      {
        objId: id,
        source: 1,
      },
      true
    );
    return !!(data && data.isSub);
  }

  // ---------- 详情 / 章节 ----------

  comic = {
    loadInfo: async (id) => {
      const statusPromise = this.getFavoriteStatus(id).catch(() => false);
      let details = null;
      let newError = null;
      try {
        const data = await this.newGet("comic2/comic/detail", { id });
        details = this.detailFromNew(data);
      } catch (e) {
        newError = e;
      }
      if (!details) {
        try {
          const data = await this.oldGet(
            `comic/detail/${encodeURIComponent(String(id))}`,
            { channel: "android" }
          );
          details = this.detailFromOld(data);
        } catch (e) {
          throw newError || e;
        }
      }
      const isFavorite = await Promise.race([
        statusPromise,
        new Promise((resolve) => setTimeout(() => resolve(false), 3000)),
      ]);
      return {
        title: details.title,
        cover: details.cover,
        description: details.description,
        tags: details.tags,
        updateTime: details.updateTime,
        chapters: details.chapters,
        isFavorite,
        subId: String(id),
      };
    },

    loadEp: async (comicId, epId) => {
      let newError = null;
      try {
        const data = await this.newGet("comic2/chapter/detail", {
          comic_id: comicId,
          chapter_id: epId,
        });
        const info = data && data.chapterInfo;
        const images =
          (info && (info.page_url_hd || info.page_url)) || [];
        if (Array.isArray(images) && images.length > 0) {
          return { images };
        }
        newError = new Error("章节图片为空");
      } catch (e) {
        newError = e;
      }
      const data = await this.oldGet(
        `comic/chapter/${encodeURIComponent(String(comicId))}/${encodeURIComponent(
          String(epId)
        )}`
      );
      const info = data && data.data;
      const images = (info && (info.page_url_hd || info.page_url)) || [];
      if (!Array.isArray(images) || images.length === 0) {
        throw newError || new Error("章节图片为空");
      }
      return { images };
    },

    loadComments: async (comicId, subId, page, replyTo) => {
      try {
        const data = await this.oldGet("comment/list", {
          page,
          size: 30,
          type: 4,
          objId: subId || comicId,
          sortBy: 1,
        });
        if (!data || !data.commentIdList || !data.commentList) {
          UI.showMessage("暂时没有评论，快来发表第一条吧~");
          return { comments: [], maxPage: 0 };
        }
        const rawIds = Array.isArray(data.commentIdList)
          ? data.commentIdList
          : [];
        const allCommentIds = rawIds
          .map((idStr) => `${idStr || ""}`.split(","))
          .flat()
          .filter((id) => id.trim() !== "");
        const validIds = [...new Set(allCommentIds)].filter((id) =>
          Object.prototype.hasOwnProperty.call(data.commentList, id)
        );
        const filteredIds = replyTo
          ? validIds.filter(
              (id) =>
                data.commentList[id] &&
                data.commentList[id].to_comment_id == replyTo
            )
          : validIds;
        const comments = filteredIds.map((id) => {
          const comment = data.commentList[id];
          return new Comment({
            userName: comment.nickname || "匿名用户",
            avatar: comment.photo || "",
            content: comment.content || "[内容已删除]",
            time: this.formatTimestamp(comment.create_time),
            replyCount: comment.reply_amount || 0,
            score: comment.like_amount || 0,
            id: String(id),
            parentId: comment.to_comment_id || null,
          });
        });
        if (comments.length === 0) {
          UI.showMessage(replyTo ? "该评论暂无回复" : "这里还没有评论哦~");
        }
        return {
          comments,
          maxPage: Math.ceil((data.total || 0) / 30),
        };
      } catch (e) {
        console.error("评论加载失败:", e);
        UI.showMessage(`加载评论失败: ${e.message}`);
        return { comments: [], maxPage: 0 };
      }
    },

    sendComment: async (comicId, subId, content, replyTo) => {
      if (!replyTo) replyTo = 0;
      await this.apiJson(
        "/app/v1/comment/add",
        {},
        "POST",
        `obj_id=${encodeURIComponent(
          String(subId)
        )}&content=${encodeURIComponent(
          content
        )}&to_comment_id=${encodeURIComponent(String(replyTo))}&type=4`,
        { "Content-Type": "application/x-www-form-urlencoded;charset=utf-8" },
        true
      );
      return "ok";
    },

    likeComment: async (comicId, subId, commentId, isLike) => {
      await this.apiJson(
        "/app/v1/comment/addLike",
        {},
        "POST",
        `commentId=${encodeURIComponent(String(commentId))}&type=4`,
        { "Content-Type": "application/x-www-form-urlencoded;charset=utf-8" },
        true
      );
      return "ok";
    },

    // 图床域名被污染且按 Host 分流：走 HTTP IP + Host；只有全部 IP 失败后才回源域名
    onImageLoad: (url, comicId, epId) => this.imageConfig(url),
    onThumbnailLoad: (url, comicId) => this.imageConfig(url),
  };

  // ---------- 图片 ----------

  parseUrlParts(raw) {
    const match = String(raw || "").match(
      /^https?:\/\/([^\/?#]+)([\/?#].*)?$/
    );
    if (!match) return null;
    return { host: match[1].toLowerCase(), rest: match[2] || "/" };
  }

  imageHeaders(withHost) {
    const headers = {
      "User-Agent":
        "Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36",
      "Accept": "image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8",
      "Accept-Language": "zh-CN,zh;q=0.9",
    };
    if (withHost) headers["Host"] = Zaimanhua.IMAGE_HOST;
    return headers;
  }

  imageConfig(rawUrl) {
    const original = String(rawUrl || "");
    const parts = this.parseUrlParts(original);
    if (!parts || parts.host !== Zaimanhua.IMAGE_HOST) {
      return { url: original };
    }
    const ips = this.cachedIps(Zaimanhua.IMAGE_HOST, Zaimanhua.IMAGE_IPS);
    const state = {
      original,
      rest: parts.rest,
      queue: ips.map((ip) => ({ type: "ip", ip })),
      triedHostname: false,
      refreshed: false,
    };
    return this.imageNextConfig(state);
  }

  imageNextConfig(state) {
    if (state.queue.length > 0) {
      return this.makeImageConfig(state, state.queue.shift());
    }
    if (!state.triedHostname) {
      state.triedHostname = true;
      return this.makeImageConfig(state, { type: "host" });
    }
    return null;
  }

  makeImageConfig(state, item) {
    const isIp = item.type === "ip";
    let url = state.original;
    if (isIp) {
      let rest = state.rest || "/";
      if (!rest.startsWith("/")) rest = "/" + rest;
      url = `http://${item.ip}${rest}`;
    }
    const config = {
      url,
      headers: isIp
        ? this.imageHeaders(Zaimanhua.IMAGE_HOST)
        : this.imageHeaders(null),
      method: "GET",
    };
    config.onLoadFailed = () => {
      const next = this.imageNextConfig(state);
      if (next) return next;
      if (!state.refreshed) {
        state.refreshed = true;
        return this.refreshImageQueue(state).then(() =>
          this.imageNextConfig(state)
        );
      }
      return null;
    };
    return config;
  }

  refreshImageQueue(state) {
    return this.refreshIps(Zaimanhua.IMAGE_HOST, true)
      .then((ips) => {
        if (ips && ips.length) {
          ips.forEach((ip) => state.queue.push({ type: "ip", ip }));
        }
      })
      .catch(() => {});
  }
}
