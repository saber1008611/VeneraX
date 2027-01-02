/** @type {import('./_venera_.js')} */
/**
 * cola漫画 (喵诺斯 MyNows) Venera 漫画源
 *
 * 官方 App: com.xtykj.app (喵诺斯)
 * 接口: https://api.pttdak.com (备用 https://api.hotedge.org)
 *
 * 该 App 的接口有以下保护，本文件全部用纯 JS 在源内实现（不依赖设备/额外安装）：
 *  1. 请求头签名 ts/sig：HMAC-MD5(反转并交换相邻字符) —— nativeGetSign()
 *  2. 搜索等 POST 表单：HPS1 v9 加密封装（ChaCha20 + Poly1305）—— sealBody()
 *  3. 响应体 sy/syd：AES-ECB/PKCS7 —— parseEnvelope()
 *  4. 章节图片请求头 jct/js/sig：JCT AEAD + MNS 签名 —— readerHeaders()
 *  5. 封面 CDN 请求头：MNS sign1 —— coverHeaders()
 *  6. 章节图片内容：AES-ECB/PKCS7(secretKey) —— decryptImage()
 *
 * 所有算法均由运行时抓包交互与 native 样本逐位核对（sign1/sign2/nativeGetSign/JCT/HPS1 v9）。
 * 仅用 BigInt、Uint8Array 与源标准 API（Network/Convert/randomInt/log）。
 */

// ======================= 分类/筛选数据（来自 App 接口字典，2026-12-25 实测） =======================
// 书库排序（发现页与分类页共用）。2026-12-25 晚在新机上逐个题材点开官方 APK 的筛选：
// 20 个题材的排序栏都只提供「上线日期」(debut) 与「评分最高」(score)，默认上线日期。
// 旧版「最近更新」不在官方筛选栏里；旧版本保存的 update 值由加载函数兜底回 debut。
// BEGIN NATIVE CLIENT IDENTITY (generated from official app runtime)
const MYNOS_MTLS_IDENTITY = {
    clientCertificate: `-----BEGIN CERTIFICATE-----
MIIEPjCCAiagAwIBAgIQe+pKN4SAauwH1fPUQMp/CTANBgkqhkiG9w0BAQsFADAg
MR4wHAYDVQQDDBVIZXJtZXMgQ2xpZW50IFJvb3QgQ0EwHhcNMjYxMjI5MTU1NDEw
WhcNMzYxMjI5MTU1NDEwWjAfMR0wGwYDVQQDDBRNeW5vcy1BbmRyb2lkLU5hdGl2
ZTCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAKNsbBFFpwszFlHxd9ji
hFVlgMHoifg/XmuaBunK1n/QIqYrylptINMSW9tfUhSL4+fBfDyPUaJPAvmosoeJ
mrIPGb7ELSbGNMllVlZPkBl4XlBv9mU8vUzfokQIett34fak2uqvJOMCUOKFyoz/
N5yUkz0lfcL1DuMcKSVSMG6bzzWSgXbYr2EjYaHhJphzkkfWL2oqKtLpj/Zv7n/D
lxsELbOVhohzt1SIypfGcRm9uN+ptdX2G1d2q5cHja4ULpdrGTp+7bvypgWmSosp
m9UZmobeKoY4zUU3ee/UibFWWKaq7w3iAkpQMogDQCtGxnKN9x8hE/s+tW1Q5Fw2
c+UCAwEAAaN1MHMwDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0l
BAwwCgYIKwYBBQUHAwIwHQYDVR0OBBYEFMfzJdmWcCX1AnYW5SDCc2S1A8EfMB8G
A1UdIwQYMBaAFFQ3jwKlDjCA83jHck5Pz2/o2pYbMA0GCSqGSIb3DQEBCwUAA4IC
AQB5HNM1Cj+wCv0iXRsy3UTg3Sttyy3bUFxB37bl8DaIx5Y4NexETAvA7fT4mZsT
Q15XbFGvRennyAZN6jbz7n1rjUIWi/Bz96TpJuM+lGrYxu4DBDQrJSBC7UUAT4Mo
IvEYNtri+Ik1RHw70dcN7knpGpsAFoXf2zlJMJC84Snt0K//YONrXy5KZT82iGfd
kfjQnaaXFmajwWgdQ1viBcrJ9PJ0WgsDFXkutLz63GviTe3GFENN0ntwfGJ4kSeg
dok40qnU7e+Apqj8iEo/XTLav734ZrK7KGNOwczaqWzICN5e8ZqHxaes9CmkXGrP
jgU9FIfgRyZ4v8YKvCNLr7wWw6MHcT05VAedIg+PQKpAkYqcwwqxIPapGH9oA1V+
mc+l+zZ3eaVxBHtDdo5OPtXBIvBQOtd7mCai12G9EBWzhrcLnhGumVCa77OGUsv9
wYy00n5TJ0CH7yc5WHbkHLNH70SX6YRIvy4xQl0QkQ2Yc1MQVBfb/amv152PS/GH
iSxVNiCASReim5EsWvXXaoQXQNnI/SMEvWBwzuU/yv1kmOF68JZrz49YKZUi8GhO
2I2AiMGLy31lDQULjDOA/wKczBdwjP9BBTzkfZfPCqGRXrcBpblUCwkYXghnOJ58
ludvH4DJtJTQcrcSYjV/rLKGH9DCYjA5Ph++uPS8m+9GEA==
-----END CERTIFICATE-----
`,
    clientKey: `-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCjbGwRRacLMxZR
8XfY4oRVZYDB6In4P15rmgbpytZ/0CKmK8pabSDTElvbX1IUi+PnwXw8j1GiTwL5
qLKHiZqyDxm+xC0mxjTJZVZWT5AZeF5Qb/ZlPL1M36JECHrbd+H2pNrqryTjAlDi
hcqM/zeclJM9JX3C9Q7jHCklUjBum881koF22K9hI2Gh4SaYc5JH1i9qKirS6Y/2
b+5/w5cbBC2zlYaIc7dUiMqXxnEZvbjfqbXV9htXdquXB42uFC6Xaxk6fu278qYF
pkqLKZvVGZqG3iqGOM1FN3nv1ImxVlimqu8N4gJKUDKIA0ArRsZyjfcfIRP7PrVt
UORcNnPlAgMBAAECggEAXmzoKDaxpRP4opI96FBBnEIQ2nmtNoYO3Wda9T0hISq2
yoLk4cjKPYsPDjsOZxbJMYCncypwRbMXif+CYDQO8TEuc/5QBGZj27Y045wHK+BT
xnBa0vX8fu18iYjIzASByIxKfW2Dh7Mv3yLk/QD+NffW926xMrN7zZfY4lqR52Yt
HiU/DTQZA6DnjxHJruxkzAq6sv7Jfh+ICmh5AAFXeEalov1vwLYocAy6Lgds6UAU
LTCR5AiDN7A0s5oZUf6UCRV2WicDUnMCluDrvPXnut2qVb2s8XoXBElbhVlXAMPt
j+uH83sc0qJQwwOBfw+lvYU0yoSIcqNatemH7mGUxQKBgQDTWtHriS25O9YQZBtM
5GOTeJjLbvc3I22hFkr2u5YLY4fTUUTp5H9n01gyDItuFK/WnUqxkktJ8hEu4xFN
hQcWkSPMON9DPtyR0cE610q8k1icsKZAd1JR+enLkYc+klmnu5Rji627B0QaMCrP
YJgLh7uxFZaioC9jiWDu+t8GOwKBgQDF8a5z4SO8hx0Q/VmD1xTUvGiCw4Cxw7Dr
u3qNlSZIInMcrvHYSZEnOx24EB/ZNwjiiphn8aHwkUF26tMjGKhZPtHsB46UN2WP
2KiHxtfNfeY/UPgEIedkFTJUVX5yWf5Dmhww21/0t8XukVk3zblKmN05NubOFp/l
zThs6BMsXwKBgQDQC8M9ReAzSPozUkcpTlvSa1CEV+uTZBVjDu2lqAtPlJ673XCn
h1v+WKSlR4HsTwKzkEtZNfdUh6pwa+W5V+wdQ6toOMdUi0lVZJL/l7MioywDuUM9
i/cFaKrBzrPBXRBRsqyjvHe79bAM00MgtSWVm/uemfCYjnN3WGCJfXsRxwKBgHG+
+9yjF4ISsmU88N+ODO5ihjv+VEnShiwwQ7BwcNsq0LM+5MLBI6RDmERZH7QWqAhm
VEYG2GQBVHkdX87fMH54VvEnNot9eeM7QT0kyoXPPyxLPvpA8VLVy2Ii7tKPXElE
mcaJiY56vEbnRzmGAmAXj6h9IAx1e9T2JOKQSdRJAoGAEJmw4+zwVYK7qeYf+Bng
zZw5RqMouJYaxorMS3x99+wvlc2nWTJXobKgZDNhVqscGtOflJkRXdwvujz0kC63
U/T2CfUwCgaYl7RXrR7rL6XFrFK5XfgwATRADP0WWvtsFUoXPWXyk0vBjorHu2fW
YD1UL5i3X5bcyqfUAxCaOms=
-----END PRIVATE KEY-----
`,
};

const MYNOS_SORTS = [
    ["上线日期", "debut"], ["评分最高", "score"],
];
// 书库分类：/api/library/list/comic/{category}/{tag}/{region}/{serialize}/{sort}/{page}.bc
const MYNOS_GENRES = [
    ["恋爱", "e0b74897"], ["搞笑", "c86edb54"], ["冒险", "75ccebcf"], ["都市", "2e80c8b3"],
    ["奇幻", "9edeacbe"], ["热血", "33137433"], ["现代", "0fa79175"], ["浪漫", "86dd20bb"],
    ["校园", "834fd70d"], ["玄幻", "cab0074f"], ["悬疑", "7c1753ed"], ["耽美", "031be9bf"],
    ["古风", "a958e726"], ["魔幻", "6ab91147"], ["大女主", "ad4574f2"], ["欧风", "88912b85"],
    ["修真", "5dc454e5"], ["同人", "c26c4a02"], ["科幻", "a7beb0a8"],
];
// 书库标签（与分类是两套独立字典，code 有重合但含义不同）
const MYNOS_TAGS = [
    ["奇幻", "9edeacbe"], ["冒险", "75ccebcf"], ["搞笑", "c86edb54"], ["都市", "2e80c8b3"], ["恋爱", "e0b74897"],
    ["校园", "834fd70d"], ["日常", "943e6d33"], ["纯爱", "6966efd6"], ["爱情", "262b4d91"], ["科幻", "a7beb0a8"],
    ["欢乐向", "6970aaf5"], ["热血", "33137433"], ["剧情", "4325d9d9"], ["治愈", "b98ebca0"], ["悬疑", "7c1753ed"],
    ["古风", "a958e726"], ["穿越", "72d8c9c1"], ["玄幻", "cab0074f"], ["战斗", "da01bb1c"], ["青春", "7528a810"],
    ["格斗", "72bd4f87"], ["轻小说", "adcbe2bc"], ["耽美", "031be9bf"], ["魔法", "66bfdeff"], ["职场", "92c38d1f"],
    ["生活", "aefcbfca"], ["异能", "47350921"], ["总裁", "061de97f"], ["大女主", "ad4574f2"], ["亲情", "29a912df"],
    ["逆袭", "68c87432"], ["重生", "75de65e2"], ["少年", "cca2ea29"], ["神鬼", "0530e6fe"], ["甜宠", "54b1fbc7"],
    ["魔幻", "6ab91147"], ["复仇", "233e3e1a"], ["唯美", "7cf5a4ac"], ["惊悚", "13f5530b"], ["灵异", "bebcce1c"],
    ["竞技", "fb13cefe"], ["四格", "c89be5f6"], ["萌系", "69097442"], ["少女", "795c6eb3"],
];
const MYNOS_GENRE_LABELS = MYNOS_GENRES.map(g => g[0]);
const MYNOS_TAG_LABELS = MYNOS_TAGS.map(t => t[0]);
const MYNOS_LIB_CATEGORY_LABELS = ["全部漫画"].concat(MYNOS_GENRE_LABELS);
const MYNOS_REGION_LABELS = ["全部地区", "国漫", "日漫", "韩漫"];
const MYNOS_STATE_LABELS = ["全部状态", "连载中", "已完结"];
// 所有走书库接口的分类标签（分类页小标签 + 地区 + 状态）
const MYNOS_LIBRARY_LABELS = MYNOS_LIB_CATEGORY_LABELS.concat(MYNOS_REGION_LABELS, MYNOS_STATE_LABELS);

// 发现页与分类页共用同一份筛选项定义，避免两处顺序/选项漂移。
// 顺序遵循 VeneraX 现有源统一习惯：排序置顶、分类第二、地区第三。
// 每项是严格的 "key-显示名"：key 会进入官方书库接口，显示名只供界面展示。
const MYNOS_FILTER_GROUPS = [
    { label: "排序", fallback: "debut", options: MYNOS_SORTS.map(s => s[1] + "-" + s[0]) },
    { label: "分类", fallback: "all", options: ["all-全部分类"].concat(MYNOS_GENRES.map(g => g[1] + "-" + g[0])) },
    { label: "地区", fallback: "all", options: ["all-全部", "cn-国漫", "jp-日漫", "kr-韩漫"] },
    { label: "状态", fallback: "all", options: ["all-全部", "serialize-连载中", "finished-已完结"] },
    { label: "标签", fallback: "all", options: ["all-全部标签"].concat(MYNOS_TAGS.map(t => t[1] + "-" + t[0])) },
];

// 分类页点进某个固定条件后，隐藏已经固定的维度并保留其余可组合条件。
// 更新流与排行榜不在这些标签集合里，因此不会显示书库筛选。
const MYNOS_CATEGORY_FILTER_VISIBILITY = {
    "排序": MYNOS_LIBRARY_LABELS,
    "分类": ["全部漫画"].concat(MYNOS_REGION_LABELS, MYNOS_STATE_LABELS),
    "地区": MYNOS_LIB_CATEGORY_LABELS.concat(MYNOS_STATE_LABELS, ["全部地区"]),
    "状态": MYNOS_LIB_CATEGORY_LABELS.concat(MYNOS_REGION_LABELS, ["全部状态"]),
    "标签": MYNOS_LIBRARY_LABELS,
};

// 官方排行榜：GET /api/rank/pages.bc 给出综合/女生/男生三页，每页由 /api/rank/page/{pageId}.bc
// 给出下列榜单；GET /api/rank/items/{rankId}.bc 一次返回整榜（无分页参数）。
// 每项的 [rankId, 官方名称] 顺序与官方接口一致；分类页用三栏分别承载这三页。
const MYNOS_RANK_GROUPS = [
    ["综合", [
        ["296f34a8980eabc4d243630a645f3483", "人气榜"],
        ["d40e5cd4a53c00b36be2e4ab920363a9", "收藏榜"],
        ["c30c5197d6a067d4ee3c1b27c3685822", "古风榜"],
        ["d114fee274df0011c097358fa2ded54b", "玄幻榜"],
        ["c5454a123013fcd500c6131a566d3e63", "韩漫榜"],
    ]],
    ["女生", [
        ["d6acec6ec26636dbdb253cd54858e3ba", "人气榜"],
        ["3d8fde771125fd741693e522121593e1", "韩漫榜"],
        ["cac8cd3c9895e84956f5356b2788ad4f", "百合榜"],
        ["e50e395af84c337c5e029b71e68346d4", "萌娃榜"],
        ["263a80fc6de89d60e9471f03b70ec0a0", "耽美榜"],
    ]],
    ["男生", [
        ["786c228a1cea483d420f87f544ba0258", "人气榜"],
        ["d4bf45deea610f392f05943e61026024", "冒险榜"],
        ["66fc611c729d9dce4d0bb9f6514a27e5", "玄幻榜"],
        ["8f20949dbb5fade1537b332a5cfe6763", "后宫榜"],
        ["e8dcedd8d03e2bd49c035d9d482440a4", "韩漫榜"],
        ["cfe8229a2c0f8da0b1dbd58c3db0a864", "重生榜"],
    ]],
];

function mynosPart(name, pairs) {
    return {
        name: name,
        type: "fixed",
        itemType: "category",
        categories: pairs.map(p => p[0]),
        categoryParams: pairs.map(p => p[1]),
    };
}

// 分类页各栏目的 [显示名, 传给 categoryComics.load 的 param]
const MYNOS_CATEGORY_PARTS = [
    // 书库分类：点某个题材后，其余 标签/地区/状态/排序 仍可在分类页里筛选
    // 固定入口，展开分类页不预取频道、专题或详情。
    mynosPart("首页频道", [["男生频道", "home:nansheng"], ["女生频道", "home:nvsheng"], ["冒险频道", "home:maoxian"], ["耽美频道", "home:danmei"], ["韩漫频道", "home:hanman"], ["日漫频道", "home:riman"]]),
    mynosPart("精选专题", [["热血 · 看了停不下来", "group:56b61efae33e19ba519bed627c9e3524"], ["系统 · 您的外挂已到", "group:69cf102d38354281836a12ed2f508c7e"], ["女主真的不好惹", "group:584da29771054f78984cfba122a5d7b1"], ["爱上另一个他", "group:ef7835e8902344528af3acc5fd3d73f5"]]),
    mynosPart("书库分类", [["全部漫画", "lib:all"]].concat(MYNOS_GENRES.map(g => [g[0], "lib:" + g[1]]))),
    mynosPart("书库地区", [["全部地区", "region:all"], ["国漫", "region:cn"], ["日漫", "region:jp"], ["韩漫", "region:kr"]]),
    mynosPart("连载状态", [["全部状态", "state:all"], ["连载中", "state:serialize"], ["已完结", "state:finished"]]),
    // 更新流：/api/content/update/page/{page}.bc 与 /api/content/new/{page}.bc
    mynosPart("更新列表", [["最近更新", "feed:update"], ["最新上架", "feed:new"]]),
    // 官方排行榜三页。显示名加组前缀防止跨榜重名，传给 load 的 rankId 才是接口参数。
].concat(MYNOS_RANK_GROUPS.map(g => mynosPart(g[0] + "排行榜", g[1].map(r => [g[0] + "·" + r[1], "rank:" + r[0]]))));

class MyNows extends ComicSource {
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

    name = "cola漫画";
    key = "mynos";
    version = "1.1.3";
    minAppVersion = "1.6.0";
    url = "https://gh-proxy.com/https://raw.githubusercontent.com/saber1008611/venera-configs/main/mynos.js";

    // url -> base64(AES-256 key)  由 loadEp 写入，onImageLoad 读取
    _imgKeys = {};

    // ======================= 基础常量 =======================
    static APP_ID = "bbfdd89ea64f7ccf31960328bf176aa8";
    static TID = "f7f002d29f501a576f6d462228369921";
    static VER = "v1.0.3.4";
    static VC = "17";
    static UA = "okhttp/4.10.0";
    static HOSTS = ["api.mynos.net:20101"];
    static PS = "319878e4fd6c1871ac48d08f419b2a5d";

    // ======================= 字节工具 =======================
    static u8(x) {
        if (x instanceof Uint8Array) return x;
        if (x instanceof ArrayBuffer) return new Uint8Array(x);
        return new Uint8Array(x);
    }
    // Venera 的 flutter_qjs 只把 ArrayBuffer 转成 Dart Uint8List：传给 Convert 的参数、
    // onResponse 的返回值都必须是 ArrayBuffer（Uint8Array 会被拆成一个普通对象）。
    static toAB(x) {
        const u = MyNows.u8(x);
        if (u.byteOffset === 0 && u.byteLength === u.buffer.byteLength) return u.buffer;
        return u.slice().buffer;
    }
    static concat(...arrs) {
        let n = 0;
        for (let i = 0; i < arrs.length; i++) n += arrs[i].length;
        const out = new Uint8Array(n);
        let o = 0;
        for (let i = 0; i < arrs.length; i++) { out.set(arrs[i], o); o += arrs[i].length; }
        return out;
    }
    static zeros(n) { return new Uint8Array(n); }
    static utf8(s) {
        s = String(s);
        const out = [];
        for (let i = 0; i < s.length; i++) {
            let c = s.charCodeAt(i);
            if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) {
                const c2 = s.charCodeAt(i + 1);
                if (c2 >= 0xdc00 && c2 <= 0xdfff) { c = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00); i++; }
            }
            if (c < 0x80) out.push(c);
            else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
            else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
            else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
        }
        return new Uint8Array(out);
    }
    static hex(b) {
        let s = "";
        for (let i = 0; i < b.length; i++) s += (b[i] < 16 ? "0" : "") + b[i].toString(16);
        return s;
    }
    static randBytes(n) {
        const out = new Uint8Array(n);
        for (let i = 0; i < n; i++) out[i] = randomInt(0, 256) & 255;
        return out;
    }
    static randomHex(n) { return MyNows.hex(MyNows.randBytes(n)); }
    // 服务端会拒绝同一份签名请求的重复提交（同 ts + 同 path 的第二次请求直接 403）。
    // VeneraX 可能并发/重复调用 loadInfo（详情与章节各拉一次），图片也可能被重试；
    // 这里让每个请求的 ts 单调唯一，从根上避免幂等重放。
    static _lastTs = 0;
    static nowTs() {
        let t = Date.now();
        if (t <= MyNows._lastTs) t = MyNows._lastTs + 1;
        MyNows._lastTs = t;
        return t;
    }
    static wordsToBytes(w) {
        const out = new Uint8Array(w.length * 4);
        for (let i = 0; i < w.length; i++) {
            out[i * 4] = w[i] & 0xff;
            out[i * 4 + 1] = (w[i] >>> 8) & 0xff;
            out[i * 4 + 2] = (w[i] >>> 16) & 0xff;
            out[i * 4 + 3] = (w[i] >>> 24) & 0xff;
        }
        return out;
    }
    static u32le(b, o) { return (b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)) >>> 0; }
    static rotl(x, n) { return ((x << n) | (x >>> (32 - n))) >>> 0; }
    static rotr(x, n) { return ((x >>> n) | (x << (32 - n))) >>> 0; }
    static leBig(b) { let n = 0n; for (let i = b.length - 1; i >= 0; i--) n = (n << 8n) | BigInt(b[i]); return n; }
    static bigLE(n, len) {
        const out = new Uint8Array(len);
        for (let i = 0; i < len; i++) { out[i] = Number(n & 0xffn); n >>= 8n; }
        return out;
    }
    static pad16(n) { return (16 - (n % 16)) % 16; }

    // ======================= BLAKE2s =======================
    static b2iv() { return [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]; }
    static b2sigma() {
        return [
            [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
            [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
            [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
            [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
            [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
            [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
            [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
            [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
            [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
            [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
        ];
    }
    // 签名和章节头会高频调用 BLAKE2s；把轮函数展开，避免每轮重复创建
    // 常量数组、闭包和旋转函数调用。输出与原实现逐位一致。
    static _b2SIGMA = null;
    static _b2KEYCACHE = {};
    static b2keyedState(key) {
        const id = MyNows.hex(key);
        const cached = MyNows._b2KEYCACHE[id];
        if (cached) return cached;
        const h = MyNows.b2iv();
        h[0] = (h[0] ^ 0x01010000 ^ ((key.length & 0xff) << 8) ^ 32) >>> 0;
        const kb = new Uint8Array(64); kb.set(key);
        MyNows.b2compress(h, kb, 0, 64, false);
        // 仅缓存内部固定密钥的 BLAKE2s 初始状态；设上限避免长期驻留任意输入。
        if (Object.keys(MyNows._b2KEYCACHE).length >= 8) MyNows._b2KEYCACHE = {};
        MyNows._b2KEYCACHE[id] = h.slice();
        return h;
    }
    static b2compress(h, block, off, t, last) {
        const SIGMA = MyNows._b2SIGMA || (MyNows._b2SIGMA = MyNows.b2sigma());
        const m = new Array(16);
        for (let i = 0, j = off; i < 16; i++, j += 4) {
            m[i] = (block[j] | (block[j + 1] << 8) | (block[j + 2] << 16) | (block[j + 3] << 24)) >>> 0;
        }
        const v = [
            h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7],
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ];
        v[12] = (v[12] ^ (t >>> 0)) >>> 0;
        v[13] = (v[13] ^ Math.floor(t / 4294967296)) >>> 0;
        if (last) v[14] = (v[14] ^ 0xffffffff) >>> 0;
        let z = 0;
        for (let r = 0; r < 10; r++) {
            const s = SIGMA[r];
            v[0] = (v[0] + v[4] + m[s[0]]) >>> 0;
            z = v[12] ^ v[0]; v[12] = (z >>> 16) | (z << 16);
            v[8] = (v[8] + v[12]) >>> 0;
            z = v[4] ^ v[8]; v[4] = (z >>> 12) | (z << 20);
            v[0] = (v[0] + v[4] + m[s[1]]) >>> 0;
            z = v[12] ^ v[0]; v[12] = (z >>> 8) | (z << 24);
            v[8] = (v[8] + v[12]) >>> 0;
            z = v[4] ^ v[8]; v[4] = (z >>> 7) | (z << 25);
            v[1] = (v[1] + v[5] + m[s[2]]) >>> 0;
            z = v[13] ^ v[1]; v[13] = (z >>> 16) | (z << 16);
            v[9] = (v[9] + v[13]) >>> 0;
            z = v[5] ^ v[9]; v[5] = (z >>> 12) | (z << 20);
            v[1] = (v[1] + v[5] + m[s[3]]) >>> 0;
            z = v[13] ^ v[1]; v[13] = (z >>> 8) | (z << 24);
            v[9] = (v[9] + v[13]) >>> 0;
            z = v[5] ^ v[9]; v[5] = (z >>> 7) | (z << 25);
            v[2] = (v[2] + v[6] + m[s[4]]) >>> 0;
            z = v[14] ^ v[2]; v[14] = (z >>> 16) | (z << 16);
            v[10] = (v[10] + v[14]) >>> 0;
            z = v[6] ^ v[10]; v[6] = (z >>> 12) | (z << 20);
            v[2] = (v[2] + v[6] + m[s[5]]) >>> 0;
            z = v[14] ^ v[2]; v[14] = (z >>> 8) | (z << 24);
            v[10] = (v[10] + v[14]) >>> 0;
            z = v[6] ^ v[10]; v[6] = (z >>> 7) | (z << 25);
            v[3] = (v[3] + v[7] + m[s[6]]) >>> 0;
            z = v[15] ^ v[3]; v[15] = (z >>> 16) | (z << 16);
            v[11] = (v[11] + v[15]) >>> 0;
            z = v[7] ^ v[11]; v[7] = (z >>> 12) | (z << 20);
            v[3] = (v[3] + v[7] + m[s[7]]) >>> 0;
            z = v[15] ^ v[3]; v[15] = (z >>> 8) | (z << 24);
            v[11] = (v[11] + v[15]) >>> 0;
            z = v[7] ^ v[11]; v[7] = (z >>> 7) | (z << 25);
            v[0] = (v[0] + v[5] + m[s[8]]) >>> 0;
            z = v[15] ^ v[0]; v[15] = (z >>> 16) | (z << 16);
            v[10] = (v[10] + v[15]) >>> 0;
            z = v[5] ^ v[10]; v[5] = (z >>> 12) | (z << 20);
            v[0] = (v[0] + v[5] + m[s[9]]) >>> 0;
            z = v[15] ^ v[0]; v[15] = (z >>> 8) | (z << 24);
            v[10] = (v[10] + v[15]) >>> 0;
            z = v[5] ^ v[10]; v[5] = (z >>> 7) | (z << 25);
            v[1] = (v[1] + v[6] + m[s[10]]) >>> 0;
            z = v[12] ^ v[1]; v[12] = (z >>> 16) | (z << 16);
            v[11] = (v[11] + v[12]) >>> 0;
            z = v[6] ^ v[11]; v[6] = (z >>> 12) | (z << 20);
            v[1] = (v[1] + v[6] + m[s[11]]) >>> 0;
            z = v[12] ^ v[1]; v[12] = (z >>> 8) | (z << 24);
            v[11] = (v[11] + v[12]) >>> 0;
            z = v[6] ^ v[11]; v[6] = (z >>> 7) | (z << 25);
            v[2] = (v[2] + v[7] + m[s[12]]) >>> 0;
            z = v[13] ^ v[2]; v[13] = (z >>> 16) | (z << 16);
            v[8] = (v[8] + v[13]) >>> 0;
            z = v[7] ^ v[8]; v[7] = (z >>> 12) | (z << 20);
            v[2] = (v[2] + v[7] + m[s[13]]) >>> 0;
            z = v[13] ^ v[2]; v[13] = (z >>> 8) | (z << 24);
            v[8] = (v[8] + v[13]) >>> 0;
            z = v[7] ^ v[8]; v[7] = (z >>> 7) | (z << 25);
            v[3] = (v[3] + v[4] + m[s[14]]) >>> 0;
            z = v[14] ^ v[3]; v[14] = (z >>> 16) | (z << 16);
            v[9] = (v[9] + v[14]) >>> 0;
            z = v[4] ^ v[9]; v[4] = (z >>> 12) | (z << 20);
            v[3] = (v[3] + v[4] + m[s[15]]) >>> 0;
            z = v[14] ^ v[3]; v[14] = (z >>> 8) | (z << 24);
            v[9] = (v[9] + v[14]) >>> 0;
            z = v[4] ^ v[9]; v[4] = (z >>> 7) | (z << 25);
        }
        for (let i = 0; i < 8; i++) h[i] = (h[i] ^ v[i] ^ v[i + 8]) >>> 0;
    }
    static blake2sKeyed(key, data) {
        if (data.length === 0) {
            const h0 = MyNows.b2iv();
            h0[0] = (h0[0] ^ 0x01010000 ^ ((key.length & 0xff) << 8) ^ 32) >>> 0;
            const kb = new Uint8Array(64); kb.set(key);
            MyNows.b2compress(h0, kb, 0, 64, true);
            return MyNows.wordsToBytes(h0);
        }
        const h = MyNows.b2keyedState(key).slice();
        let off = 0, t = 64;
        const n = data.length;
        while (n - off > 64) { MyNows.b2compress(h, data, off, t + 64, false); off += 64; t += 64; }
        const rem = data.subarray(off);
        const blk = new Uint8Array(64); blk.set(rem);
        MyNows.b2compress(h, blk, 0, t + rem.length, true);
        return MyNows.wordsToBytes(h);
    }

    // ======================= ChaCha20 (64-bit counter / 64-bit nonce) =======================
    static chachaCore(keyWords, w12, w13, w14, w15) {
        const st = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574].concat(keyWords, [w12 >>> 0, w13 >>> 0, w14 >>> 0, w15 >>> 0]);
        const x = st.slice();
        const qr = (a, b, c, d) => {
            x[a] = (x[a] + x[b]) >>> 0; x[d] = MyNows.rotl((x[d] ^ x[a]) >>> 0, 16);
            x[c] = (x[c] + x[d]) >>> 0; x[b] = MyNows.rotl((x[b] ^ x[c]) >>> 0, 12);
            x[a] = (x[a] + x[b]) >>> 0; x[d] = MyNows.rotl((x[d] ^ x[a]) >>> 0, 8);
            x[c] = (x[c] + x[d]) >>> 0; x[b] = MyNows.rotl((x[b] ^ x[c]) >>> 0, 7);
        };
        for (let r = 0; r < 10; r++) {
            qr(0, 4, 8, 12); qr(1, 5, 9, 13); qr(2, 6, 10, 14); qr(3, 7, 11, 15);
            qr(0, 5, 10, 15); qr(1, 6, 11, 12); qr(2, 7, 8, 13); qr(3, 4, 9, 14);
        }
        for (let i = 0; i < 16; i++) x[i] = (x[i] + st[i]) >>> 0;
        return MyNows.wordsToBytes(x);
    }
    static chachaKeyWords(key) {
        const k = new Array(8);
        for (let i = 0; i < 8; i++) k[i] = MyNows.u32le(key, i * 4);
        return k;
    }
    static chachaBlock(key, counter, nonce) {
        return MyNows.chachaCore(MyNows.chachaKeyWords(key), Number(counter & 0xffffffffn), Number((counter >> 32n) & 0xffffffffn), MyNows.u32le(nonce, 0), MyNows.u32le(nonce, 4));
    }
    static chachaXor(key, counter, nonce, input) {
        const k = MyNows.chachaKeyWords(key);
        const out = new Uint8Array(input.length);
        for (let off = 0; off < input.length; off += 64) {
            const ctr = counter + BigInt(off / 64);
            const blk = MyNows.chachaCore(k, Number(ctr & 0xffffffffn), Number((ctr >> 32n) & 0xffffffffn), MyNows.u32le(nonce, 0), MyNows.u32le(nonce, 4));
            const n = Math.min(64, input.length - off);
            for (let i = 0; i < n; i++) out[off + i] = input[off + i] ^ blk[i];
        }
        return out;
    }

    // HPS1 v9 的 ChaCha20：状态字 w12=1,2,3… 计数，w13..w15 来自 R（12 字节）
    static hpsXor(key, R, input) {
        const k = MyNows.chachaKeyWords(key);
        const c = MyNows.u32le(R, 0), w14 = MyNows.u32le(R, 4), w15 = MyNows.u32le(R, 8);
        const out = new Uint8Array(input.length);
        let ctr = 1;
        for (let off = 0; off < input.length; off += 64) {
            const blk = MyNows.chachaCore(k, ctr++, c, w14, w15);
            const n = Math.min(64, input.length - off);
            for (let i = 0; i < n; i++) out[off + i] = input[off + i] ^ blk[i];
        }
        return out;
    }

    // ======================= Poly1305 =======================
    static poly1305(key, msg) {
        const r = MyNows.leBig(key.subarray(0, 16)) & 0x0ffffffc0ffffffc0ffffffc0fffffffn;
        const s = MyNows.leBig(key.subarray(16, 32));
        const p = (1n << 130n) - 5n;
        let acc = 0n;
        for (let i = 0; i < msg.length; i += 16) {
            const blk = msg.subarray(i, Math.min(i + 16, msg.length));
            const n = MyNows.leBig(blk) + (1n << BigInt(8 * blk.length));
            acc = ((acc + n) * r) % p;
        }
        return MyNows.bigLE((acc + s) & ((1n << 128n) - 1n), 16);
    }

    // ======================= JCT (章节图片请求体 jct) =======================
    static jctSchedule(rand) {
        const T = [0x05023e7d, 0xe698aba7, 0x8d3a84a7, 0x7c39ad9f, 0xbc68a3db, 0xfeaa9a74, 0x400e1572, 0x1dd731d4,
            0x5ad5c074, 0xd3849798, 0x5cd235dd, 0xd6903e33, 0xdf6ba918, 0xa3418a67, 0x7c3e4c45, 0x14e3fd0b];
        const ROT = [27, 23, 19, 15, 11, 7, 3, 30];
        const kw = new Array(8);
        for (let i = 0; i < 8; i++) kw[i] = MyNows.rotr((T[i] ^ T[i + 8]) >>> 0, ROT[i]);
        const K = MyNows.wordsToBytes(kw);
        const H = MyNows.blake2sKeyed(K, MyNows.concat(MyNows.utf8("Mynos.JCT/v1/key"), rand.subarray(0, 16)));
        const counter = BigInt(MyNows.u32le(rand, 16)) << 32n;
        return { H: H, counter: counter, nonce: rand.subarray(20, 28) };
    }
    static encryptJct(plain) {
        const pt = typeof plain === "string" ? MyNows.utf8(plain) : plain;
        const rand = MyNows.randBytes(28);
        const header = MyNows.concat(new Uint8Array([0x4a, 0x43, 0x54, 0x01, 0x02]), rand);
        const sch = MyNows.jctSchedule(rand);
        const block0 = MyNows.chachaBlock(sch.H, sch.counter, sch.nonce);
        const ct = MyNows.chachaXor(sch.H, sch.counter + 1n, sch.nonce, pt);
        const polyMsg = MyNows.concat(header, new Uint8Array(MyNows.pad16(header.length)), ct, new Uint8Array(MyNows.pad16(ct.length)), MyNows.bigLE(BigInt(header.length), 8), MyNows.bigLE(BigInt(ct.length), 8));
        const tag = MyNows.poly1305(block0.subarray(0, 32), polyMsg);
        const raw = MyNows.concat(header, ct, tag);
        // base64url（无填充）
        const B64U = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
        let out = "";
        for (let i = 0; i < raw.length; i += 3) {
            const b0 = raw[i], b1 = i + 1 < raw.length ? raw[i + 1] : 0, b2 = i + 2 < raw.length ? raw[i + 2] : 0;
            const v = (b0 << 16) | (b1 << 8) | b2;
            const n = Math.min(3, raw.length - i) + 1;
            for (let j = 0; j < n; j++) out += B64U[(v >> (18 - 6 * j)) & 63];
        }
        return out;
    }

    // ======================= MNS sign1 / sign2 / nativeGetSign =======================
    static deriveMnsKey(algo) {
        const A = [0xb8d5c2b9, 0xbe80068d, 0x5c162e19, 0x255cafbe, 0xd0fcd202, 0x7df5298f, 0xf294db40, 0xce7f2f8b, 0xbf25c2c6, 0x0ea3e8ee, 0xc2a5ab6b, 0x291702ec, 0xfbbd72fc, 0x00987c0e, 0xbf58042c, 0xf19e6c3e];
        const B = [0xa3619f27, 0x5c8db4e1, 0xf0726a39, 0x19b5c8d3, 0x847ea162, 0xd6c32f95, 0x2a91e7b4, 0x6fb048cd, 0xb7931d6e, 0x43ea8c21, 0x9d64f5b8, 0xe21870af, 0x357bc942, 0xca4e16d9, 0x7082ab35, 0x1fc6d893];
        const C = [3, 7, 11, 15, 19, 23, 27, 31, 5, 9, 13, 17, 21, 25, 29, 1];
        const base = (algo - 1) * 8;
        const w = new Array(8);
        for (let j = 0; j < 8; j++) w[j] = MyNows.rotl((A[base + j] ^ B[base + j]) >>> 0, C[base + j]);
        return MyNows.wordsToBytes(w);
    }
    static mnsStream(algo, key, data) {
        const k = MyNows.chachaKeyWords(key);
        let s0 = k[0], s1 = k[1], s2 = k[2], s3 = (k[3] ^ algo) >>> 0;
        const rA = algo === 1 ? 5 : 7, rT = algo === 1 ? 13 : 15, rB = algo === 1 ? 9 : 11, rC = algo === 1 ? 17 : 19;
        const out = new Uint8Array(data.length);
        const n = data.length;
        for (let i = 0; i < n; i++) {
            const x = algo === 1 ? data[i] : data[n - 1 - i];
            const a = (MyNows.rotl((s0 + 0x9e3779b9 + ((s3 ^ x) >>> 0)) >>> 0, rA) ^ s1) >>> 0;
            const t = MyNows.rotl((s2 + s3 + 0x7f4a7c15) >>> 0, rT);
            const b = (MyNows.rotl((((i + a) >>> 0) ^ s1) >>> 0, rB) + s2) >>> 0;
            const c = (a ^ t) >>> 0;
            s3 = (MyNows.rotl((b ^ s3) >>> 0, rC) + i) >>> 0;
            out[i] = x ^ ((t >>> ((i * 8) & 0x18)) & 0xff);
            s0 = a; s1 = b; s2 = c;
        }
        return out;
    }
    static mnsBuffer(algo, data) {
        const key = MyNows.deriveMnsKey(algo);
        const ct = MyNows.mnsStream(algo, key, data);
        const len = data.length;
        const hdr = new Uint8Array(12);
        hdr[0] = 0x4d; hdr[1] = 0x4e; hdr[2] = 0x53; hdr[3] = algo;
        let l = BigInt(len);
        for (let j = 0; j < 8; j++) { hdr[4 + j] = Number(l & 0xffn); l >>= 8n; }
        return { key: key, buf: MyNows.concat(hdr, ct) };
    }
    static sign1(data) {
        if (typeof data === "string") data = MyNows.utf8(data);
        const r = MyNows.mnsBuffer(1, data);
        return MyNows.hex(MyNows.blake2sKeyed(r.key, r.buf));
    }
    static sign2(data) {
        if (typeof data === "string") data = MyNows.utf8(data);
        const r = MyNows.mnsBuffer(2, data);
        const D = MyNows.blake2sKeyed(r.key, r.buf);
        const h = MyNows.b2keyedState(r.key).slice();
        const Bb = new Uint8Array(64);
        Bb[0] = 0x4d; Bb[1] = 0x4e; Bb[2] = 0x53; Bb[3] = 0x32; Bb[4] = 0x46;
        let l = BigInt(data.length);
        for (let j = 0; j < 8; j++) { Bb[5 + j] = Number(l & 0xffn); l >>= 8n; }
        Bb.set(D, 13);
        MyNows.b2compress(h, Bb, 0, 109, true);
        return MyNows.hex(MyNows.wordsToBytes(h));
    }
    static md5(msg) {
        const MD5_S = [7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21];
        const MD5_K = new Array(64);
        for (let i = 0; i < 64; i++) MD5_K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296) >>> 0;
        const len = msg.length;
        const padLen = ((len + 8) >> 6 << 6) + 64;
        const m = new Uint8Array(padLen);
        m.set(msg); m[len] = 0x80;
        let bits = BigInt(len) * 8n;
        for (let i = 0; i < 8; i++) { m[padLen - 8 + i] = Number(bits & 0xffn); bits >>= 8n; }
        let a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
        const M = new Array(16);
        for (let off = 0; off < padLen; off += 64) {
            for (let i = 0; i < 16; i++) M[i] = MyNows.u32le(m, off + i * 4);
            let A = a0, B = b0, Cc = c0, D = d0;
            for (let i = 0; i < 64; i++) {
                let F, g;
                if (i < 16) { F = (B & Cc) | (~B & D); g = i; }
                else if (i < 32) { F = (D & B) | (~D & Cc); g = (5 * i + 1) % 16; }
                else if (i < 48) { F = B ^ Cc ^ D; g = (3 * i + 5) % 16; }
                else { F = Cc ^ (B | ~D); g = (7 * i) % 16; }
                F = (F + A + MD5_K[i] + M[g]) >>> 0;
                A = D; D = Cc; Cc = B;
                B = (B + MyNows.rotl(F, MD5_S[i])) >>> 0;
            }
            a0 = (a0 + A) >>> 0; b0 = (b0 + B) >>> 0; c0 = (c0 + Cc) >>> 0; d0 = (d0 + D) >>> 0;
        }
        const out = new Uint8Array(16);
        const ws = [a0, b0, c0, d0];
        for (let i = 0; i < 4; i++) {
            out[i * 4] = ws[i] & 0xff; out[i * 4 + 1] = (ws[i] >>> 8) & 0xff;
            out[i * 4 + 2] = (ws[i] >>> 16) & 0xff; out[i * 4 + 3] = (ws[i] >>> 24) & 0xff;
        }
        return out;
    }
    static hmacMd5(key, msg) {
        if (key.length > 64) key = MyNows.md5(key);
        const k = new Uint8Array(64); k.set(key);
        const ip = new Uint8Array(64 + msg.length), op = new Uint8Array(80);
        for (let i = 0; i < 64; i++) { ip[i] = k[i] ^ 0x36; op[i] = k[i] ^ 0x5c; }
        ip.set(msg, 64);
        op.set(MyNows.md5(ip), 64);
        return MyNows.md5(op);
    }
    static nativeGetSign(s) {
        const a = Array.from(s).reverse();
        for (let i = 0; i + 1 < a.length; i += 2) { const t = a[i]; a[i] = a[i + 1]; a[i + 1] = t; }
        return MyNows.hex(MyNows.hmacMd5(MyNows.utf8("kB7lZ9sI1qQ1wB7c"), MyNows.utf8(a.join(""))));
    }

    // ======================= HPS1 v9 表单加密封装 =======================
    static tlv(parts) {
        const bufs = [];
        for (let i = 0; i < parts.length; i++) {
            const p = parts[i];
            const b = (p instanceof Uint8Array) ? p : MyNows.utf8(String(p));
            const len = new Uint8Array(4);
            const n = b.length;
            len[0] = (n >>> 24) & 255; len[1] = (n >>> 16) & 255; len[2] = (n >>> 8) & 255; len[3] = n & 255;
            bufs.push(len, b);
        }
        return MyNows.concat(...bufs);
    }
    static sha256(d) { return new Uint8Array(Convert.sha256(MyNows.toAB(d))); }
    static hmac256(k, d) { return new Uint8Array(Convert.hmac(MyNows.toAB(k), MyNows.toAB(d), "sha256")); }
    static hpsTag(key, R, aad, ct) {
        const c = MyNows.u32le(R, 0);
        const pk = MyNows.chachaCore(MyNows.chachaKeyWords(key), 0, c, MyNows.u32le(R, 4), MyNows.u32le(R, 8)).subarray(0, 32);
        const macData = MyNows.concat(aad, new Uint8Array(MyNows.pad16(aad.length)), ct, new Uint8Array(MyNows.pad16(ct.length)), MyNows.bigLE(BigInt(aad.length), 8), MyNows.bigLE(BigInt(ct.length), 8));
        return MyNows.poly1305(pk, macData);
    }
    static sealBody(ptText, ts, tid, aid) {
        const pt = MyNows.utf8(ptText);
        if (pt.length < 2 || pt.length > 8 * 1024 * 1024) throw new Error("HPS1 plaintext size invalid");
        if (pt[0] !== 0x7b || pt[pt.length - 1] !== 0x7d) throw new Error("HPS1 plaintext must be JSON object");
        const sm = "v9";
        const aad = MyNows.tlv(["HPS1", sm, "POST", ts, tid, aid]);
        const d1 = MyNows.tlv(["HPS1", "v9", ts, aid, tid]);
        const R = MyNows.randBytes(12);
        const prk = MyNows.hmac256(R, MyNows.sha256(d1));
        const info = MyNows.utf8("Hermes.ParametersSafety/v1/" + sm);
        const t1 = MyNows.hmac256(prk, MyNows.concat(info, new Uint8Array([1])));
        const ct = MyNows.hpsXor(t1, R, pt);
        const tag = MyNows.hpsTag(t1, R, aad, ct);
        const raw = MyNows.concat(R, tag, ct);
        const b64 = Convert.encodeBase64(MyNows.toAB(raw));
        return JSON.stringify({ v: 1, sm: sm, data: String(b64) });
    }

    // ======================= 响应解密 / 图片解密 =======================
    static unpad(bytes) {
        if (!bytes.length) return bytes;
        const p = bytes[bytes.length - 1];
        if (p >= 1 && p <= 16 && p <= bytes.length) {
            let ok = true;
            for (let i = bytes.length - p; i < bytes.length; i++) if (bytes[i] !== p) { ok = false; break; }
            if (ok) return bytes.subarray(0, bytes.length - p);
        }
        return bytes;
    }
    static parseEnvelope(text) {
        let j;
        try { j = JSON.parse(text); } catch (e) { throw new Error("接口返回非 JSON: " + String(text).slice(0, 80)); }
        if (j && j.sy && typeof j.syd === "string" && j.sy.sk && j.sy.sk[0]) {
            const key = new Uint8Array(Convert.decodeBase64(j.sy.sk[0]));
            const ct = new Uint8Array(Convert.decodeBase64(j.syd));
            const dec = new Uint8Array(Convert.decryptAesEcb(MyNows.toAB(ct), MyNows.toAB(key)));
            const plain = Convert.decodeUtf8(MyNows.toAB(MyNows.unpad(dec)));
            j.data = JSON.parse(plain);
        }
        if (!j || j.s !== 1) {
            const msg = j && (j.msg || j.message || j.m) ? (j.msg || j.message || j.m) : "";
            throw new Error("接口错误(s=" + (j ? j.s : "?") + (j && j.e !== undefined ? ",e=" + j.e : "") + ")" + (msg ? " " + msg : ""));
        }
        return j.data;
    }
    static decryptImage(data, keyB64) {
        const ct = MyNows.u8(data);
        if (!keyB64) return ct;
        if (ct.length === 0 || ct.length % 16 !== 0) return ct;
        try {
            const key = new Uint8Array(Convert.decodeBase64(keyB64));
            const dec = new Uint8Array(Convert.decryptAesEcb(MyNows.toAB(ct), MyNows.toAB(key)));
            return MyNows.unpad(dec);
        } catch (e) {
            return ct;
        }
    }

    // ======================= 请求头与请求 =======================
    static urlPath(url) { return String(url).replace(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^\/]+/, ""); }
    static isCoverHost(url) { return /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/([^\/]+\.)?chinaz\.cdn\.bcebos\.com([:\/]|$)/i.test(String(url)); }

    static apiHeaders(path, ts) {
        const sig = MyNows.nativeGetSign(encodeURIComponent(path) + MyNows.TID + ts);
        return {
            "User-Agent": MyNows.UA,
            "Accept-Encoding": "gzip",
            "Connection": "Keep-Alive",
            "Cache-Control": "public,max-age=600",
            "ts": ts,
            "sig": sig,
            "referer": MyNows.APP_ID,
            "v": MyNows.VER,
            "vc": MyNows.VC,
            "tid": MyNows.TID,
        };
    }
    static coverHeaders(path, ts) {
        const sig = MyNows.sign1(encodeURIComponent(path) + MyNows.TID + ts);
        return {
            "referer": MyNows.APP_ID,
            "ts": ts,
            "tid": MyNows.TID,
            "v": MyNows.VER,
            "vc": MyNows.VC,
            "sig": sig,
            "User-Agent": MyNows.UA,
            "Accept-Encoding": "gzip",
        };
    }
    static readerHeaders(path, tsNum) {
        const ts = String(tsNum);
        const obj = { vt: tsNum, lc: 0, wt: 0, at: 0, tid: MyNows.TID, uid: "", st: String(tsNum - 4000), tk: "", ps: MyNows.PS };
        const jct = MyNows.encryptJct(JSON.stringify(obj));
        const js = MyNows.nativeGetSign(jct);
        const sig = MyNows.sign2(MyNows.utf8(encodeURIComponent(path) + js + MyNows.TID + MyNows.APP_ID + ts));
        return {
            "jct": jct,
            "js": js,
            "referer": MyNows.APP_ID,
            "ts": ts,
            "tid": MyNows.TID,
            "v": MyNows.VER,
            "vc": MyNows.VC,
            "sig": sig,
            "User-Agent": MyNows.UA,
            "Accept-Encoding": "gzip",
            "Connection": "Keep-Alive",
            "Cache-Control": "public,max-age=3600",
        };
    }

    _requests = new Map();
    _offline = new Map();
    _blockedUntil = 0;
    _blockedReason = "";

    restricted(reason, until) {
        this._blockedReason = reason;
        this._blockedUntil = until;
        try { this.saveData("apiPause", { reason, until }); } catch (_) {}
    }

    checkPause() {
        if (!this._blockedUntil) {
            try {
                const pause = this.loadData("apiPause");
                if (pause && pause.until > Date.now()) {
                    this._blockedUntil = pause.until;
                    this._blockedReason = pause.reason;
                }
            } catch (_) {}
        }
        if (Date.now() < this._blockedUntil) {
            const seconds = Math.ceil((this._blockedUntil - Date.now()) / 1000);
            throw new Error(this._blockedReason + "，请在 " + seconds + " 秒后重试");
        }
    }

    async request(method, path, body) {
        const failures = [];
        const fail = (line, msg) => failures.push(line + " " + msg);
        for (let i = 0; i < MyNows.HOSTS.length; i++) {
            this.checkPause();
            const host = MyNows.HOSTS[i];
            const line = i === 0 ? "主线路" : "备用线路";
            const outage = this._offline.get(host);
            if (outage && outage.until > Date.now()) {
                fail(line, outage.reason);
                continue;
            }
            try {
                const ts = String(MyNows.nowTs());
                const headers = MyNows.apiHeaders(path, ts);
                let data;
                if (method !== "GET" && body !== undefined && body !== null) {
                    let text = typeof body === "string" ? body : JSON.stringify(body);
                    if (method === "POST") text = MyNows.sealBody(text, ts, MyNows.TID, MyNows.APP_ID);
                    data = text;
                    headers["Content-Type"] = "application/json; charset=utf-8";
                }
                const res = await Network.sendRequest(method, "https://" + host + path, headers, data, MYNOS_MTLS_IDENTITY);
                if (res.status === 429 || res.status === 403) {
                    const retry = String(res.headers?.["retry-after"] || res.headers?.["Retry-After"] || "").trim();
                    const deadline = /^\d+$/.test(retry) ? Date.now() + Number(retry) * 1000 : Date.parse(retry);
                    fail(line, "HTTP " + res.status);
                    const until = Math.max(Date.now() + 60000, Number.isFinite(deadline) ? deadline : 0);
                    this.restricted("访问受限（" + failures.join("，") + "）", until);
                    this.checkPause();
                }
                if (res.status !== 200) {
                    if (res.status < 500) throw new Error("接口错误（" + line + " HTTP " + res.status + "）");
                    fail(line, "HTTP " + res.status);
                    this._offline.set(host, { reason: "HTTP " + res.status, until: Date.now() + 120000 });
                    continue;
                }
                this._offline.delete(host);
                return MyNows.parseEnvelope(res.body);
            } catch (e) {
                const message = String(e && e.message ? e.message : e);
                if (/^(访问受限|接口错误)/.test(message)) throw e;
                fail(line, "连接或响应异常: " + message);
            }
        }
        throw new Error("cola漫画暂不可用（" + failures.join("，") + "），请稍后重试");
    }

    async apiGet(path) {
        if (this._requests.has(path)) return this._requests.get(path);
        const task = this.request("GET", path, undefined);
        this._requests.set(path, task);
        try { return await task; } finally { this._requests.delete(path); }
    }

    // Only public library pages. Never persist headers, login data or chapter URLs.
    async libraryPage(path, page) {
        const key = "libraryPagesV1";
        const entries = () => {
            try {
                const rows = this.loadData(key);
                if (Array.isArray(rows)) return rows.filter(row =>
                    row && row.at <= Date.now() && Date.now() - row.at < 86400000 && Array.isArray(row.comics));
            } catch (_) {}
            return [];
        };
        try {
            const result = this.pageResult(await this.apiGet(path), page);
            if (result.comics.length) {
                try {
                    const rows = entries().filter(row => row.path !== path);
                    const comics = result.comics.map(c => ({
                        id: c.id, title: c.title, cover: c.cover, tags: c.tags, subTitle: c.subTitle || c.subtitle || "",
                    }));
                    this.saveData(key, [{ path, at: Date.now(), comics }, ...rows].slice(0, 6));
                } catch (_) {}
            }
            return result;
        } catch (e) {
            if (!/^(访问受限|cola漫画暂不可用)/.test(String(e.message))) throw e;
            const saved = entries().find(row => row.path === path);
            if (!saved) throw e;
            const comics = saved.comics.map(c => new Comic({ ...c, subTitle: "缓存 · " + c.subTitle }));
            return { comics, maxPage: page };
        }
    }
    apiPost(path, body) { return this.request("POST", path, body); }

    // ======================= 数据映射工具 =======================
    static splitSlash(s) {
        return String(s || "").split("/").map(x => x.trim()).filter(x => x.length > 0);
    }
    makeComic(raw) {
        if (!raw) return null;
        const id = raw.id || raw.relationId || "";
        if (!id) return null;
        const authors = raw.authors || raw.creators || "";
        return new Comic({
            id: String(id),
            title: String(raw.name || raw.title || ""),
            subTitle: typeof authors === "string" ? authors : "",
            cover: String(raw.coverUrl || ""),
            tags: MyNows.filterTags([...new Set([
                ...MyNows.splitSlash(raw.tags), ...MyNows.splitSlash(raw.categores),
            ])]),
            description: String(raw.description || ""),
        });
    }
    pageResult(d, page) {
        const list = (d && Array.isArray(d.its)) ? d.its : [];
        const comics = [];
        for (let i = 0; i < list.length; i++) {
            const c = this.makeComic(list[i]);
            if (c) comics.push(c);
        }
        let maxPage;
        if (d && d.n) maxPage = page + 1;
        else if (comics.length === 0 && page > 1) maxPage = page - 1;
        else maxPage = page;
        return { comics: comics, maxPage: maxPage };
    }
    rankResult(d) {
        const list = Array.isArray(d) ? d : (d && Array.isArray(d.its) ? d.its : []);
        const comics = [];
        for (let i = 0; i < list.length; i++) {
            const raw = list[i];
            if (!raw || !raw.relationId) continue;
            // 榜单条目的 id 是榜单记录 ID；点击详情/章节必须用 relationId（真实漫画 ID）。
            const c = this.makeComic({
                id: String(raw.relationId),
                name: raw.name,
                authors: raw.authors,
                coverUrl: raw.coverUrl,
                tags: raw.tags,
                categores: raw.categores,
                description: raw.description,
            });
            if (c) comics.push(c);
        }
        // 榜单接口一次返回整榜，没有 page 参数，不能按普通列表的 n 标志递增页码。
        return { comics: comics, maxPage: 1 };
    }

    // ======================= 发现页 =======================
    // VeneraX 4.40.x 的发现页：同一个源只保留一个 tab（显示 category.title），
    // 其余栏目都放进分类页。explore 仍保留唯一一页，title 沿用历史已登记的
    // "推荐"，这样手机端升级脚本后不需要手动改「发现页设置」。
    explore = [
        {
            title: "推荐",
            type: "multiPageComicList",
            // 发现页也能直接完成官方书库的完整筛选，不再只有排序。
            optionList: MYNOS_FILTER_GROUPS.map(g => ({
                label: g.label,
                type: "select",
                default: g.fallback,
                options: g.options.slice(),
            })).concat([{
                label: "榜单", type: "select",
                options: ["-不启用", ...MYNOS_RANK_GROUPS.flatMap(([label, rows]) =>
                    rows.map(([id, name]) => id + "-" + label + "·" + name))],
            }]),
            load: async (page, options, filters) => {
                const rank = filters?.["榜单"] || options?.[5]
                if (rank && MYNOS_RANK_GROUPS.some(g => g[1].some(r => r[0] === rank))) {
                    return this.categoryComics.load("排行榜", "rank:" + rank, [], page)
                }
                // filters 由 VeneraX 按 label 传入；options 是同顺序的选中 key。
                // 两种入参都接受，且每一项都按该组合法 key 白名单归一化。
                const picked = MyNows.resolveFilters(MYNOS_FILTER_GROUPS, options, filters);
                const p = Math.max(1, Number(page) || 1);
                const path = `/api/library/list/comic/${picked["分类"]}/${picked["标签"]}/${picked["地区"]}/${picked["状态"]}/${picked["排序"]}/${p}.bc`;
                return this.libraryPage(path, p);
            },
        },
    ];

    // ======================= 分类页 =======================
    category = {
        title: "cola漫画",
        parts: MYNOS_CATEGORY_PARTS,
    };

    categoryComics = {
        // 选项字符串格式 `key-显示值`，key 必须与接口参数一致：
        // 分类/标签是接口字典里的 code，地区/状态/排序是接口枚举值。
        // 与发现页同序：排序、分类、地区、状态、标签；每组都有 label/showWhen。
        optionList: MYNOS_FILTER_GROUPS.map(g => ({
            label: g.label,
            type: "select",
            default: g.fallback,
            options: g.options.slice(),
            showWhen: MYNOS_CATEGORY_FILTER_VISIBILITY[g.label].slice(),
        })),
        // 与 VeneraX CategoryComicsPage.findData 相同的 showWhen/notShowWhen 规则，
        // 用来把 load 收到的 options（按可见分组顺序排列的选中 key）对回各组。
        load: async (category, param, options, page) => {
            const p = Math.max(1, Number(page) || 1);
            const pre = String(param || "");
            const cut = pre.indexOf(":");
            const kind = cut >= 0 ? pre.slice(0, cut) : pre;
            const arg = cut >= 0 ? pre.slice(cut + 1) : "";

            if (kind === "home" || kind === "group") {
                if (!/^[a-z0-9]+$/i.test(arg)) throw new Error("栏目参数无效");
                const d = await this.apiGet(`/api/content/item/${kind}/${arg}/${p}.bc`);
                const seen = new Set(), its = [];
                for (const row of (Array.isArray(d?.its) ? d.its : [])) {
                    if (row?.type !== "comic" || !row.relationId || seen.has(row.relationId)) continue;
                    seen.add(row.relationId);
                    its.push({...row, id:row.relationId});
                }
                return this.pageResult({its, n:d?.n}, p);
            }
            if (kind === "rank") {
                const d = await this.apiGet(`/api/rank/items/${encodeURIComponent(arg)}.bc`);
                return this.rankResult(d);
            }
            if (kind === "feed") {
                const path = arg === "new" ? `/api/content/new/${p}.bc` : `/api/content/update/page/${p}.bc`;
                const d = await this.apiGet(path);
                return this.pageResult(d, p);
            }

            const catName = String(category || "");
            // 点哪个分类/地区/状态，就把它作为固定条件；其余条件由筛选选项决定。
            let cat = "all", tag = "all", region = "all", serialize = "all", sort = "debut";
            if (kind === "lib") cat = arg || "all";
            else if (kind === "tag") tag = arg || "all";
            else if (kind === "region") region = arg || "all";
            else if (kind === "state") serialize = arg || "all";
            else if (kind === "sort") sort = arg || "debut";

            const groups = this.categoryOptionGroups(catName);
            const picked = MyNows.resolveFilters(groups, options, {});
            if (picked["分类"] && picked["分类"] !== "all") cat = picked["分类"];
            if (picked["标签"] && picked["标签"] !== "all") tag = picked["标签"];
            if (picked["地区"] && picked["地区"] !== "all") region = picked["地区"];
            if (picked["状态"] && picked["状态"] !== "all") serialize = picked["状态"];
            // 旧版筛选记住的 update 等已下线值已由白名单统一回落到 debut。
            if (picked["排序"]) sort = picked["排序"];

            const path = `/api/library/list/comic/${encodeURIComponent(cat)}/${encodeURIComponent(tag)}/${encodeURIComponent(region)}/${encodeURIComponent(serialize)}/${encodeURIComponent(sort)}/${p}.bc`;
            return this.libraryPage(path, p);
        },
    };

    // 返回某分类下实际可见的筛选项（顺序与 optionList 声明顺序一致）。
    categoryOptionGroups(category) {
        const name = String(category || "");
        return this.categoryComics.optionList.filter(g => {
            if (Array.isArray(g.notShowWhen) && g.notShowWhen.indexOf(name) >= 0) return false;
            if (Array.isArray(g.showWhen)) return g.showWhen.indexOf(name) >= 0;
            return true;
        });
    }

    // 把一组选项的提交值还原成接口 key。VeneraX 提交 key；
    // 同时接受界面显示名，方便旧配置迁移和外部直接调用。
    static normalizeFilterValue(group, value) {
        if (value === undefined || value === null) return group.fallback;
        const raw = String(value);
        for (let i = 0; i < group.options.length; i++) {
            const opt = String(group.options[i]);
            const cut = opt.indexOf("-");
            if (cut > 0 && (raw === opt.slice(0, cut) || raw === opt.slice(cut + 1))) return opt.slice(0, cut);
        }
        return group.fallback;
    }

    // 按 label 解析 filters；若调用方只传位置参数，则按 groups 当前顺序回退。
    // 绝不透传未知值：旧版本保存的 update/最近更新 等会统一落到该组默认值。
    static resolveFilters(groups, options, filters) {
        const f = (filters && typeof filters === "object") ? filters : {};
        const picked = {};
        for (let i = 0; i < groups.length; i++) {
            const g = groups[i];
            let raw = f[g.label];
            if (raw === undefined || raw === null || raw === "") raw = Array.isArray(options) ? options[i] : undefined;
            picked[g.label] = MyNows.normalizeFilterValue(g, raw);
        }
        return picked;
    }

    // ======================= 搜索 =======================
    search = {
        // VeneraX 真实调用签名是 (keyword, searchOption, page, filters)；接口只返回一页，这里只取 keyword。
        load: async (keyword) => {
            const kw = String(keyword || "").trim();
            if (!kw) return { comics: [], maxPage: 1 };
            const clientTime = MyNows.nowTs();
            const traceId = MyNows.randomHex(16);
            const body = {
                keywords: kw,
                source: "input",
                sourceId: "",
                clientTime: clientTime,
                token: "",
                userId: "",
                traceId: traceId,
                appId: MyNows.APP_ID,
                sign: MyNows.hex(MyNows.md5(MyNows.utf8(MyNows.APP_ID + traceId + clientTime + "kJ9qG3lQ"))),
            };
            const d = await this.apiPost("/api/search/keywords", body);
            const list = Array.isArray(d) ? d : [];
            const comics = [];
            for (let i = 0; i < list.length; i++) {
                const e = list[i];
                if (!e) continue;
                const c = e.comic && e.comic.id ? e.comic : (e.type === "comic" && e.id ? e : null);
                if (!c) continue;
                const mc = this.makeComic(c);
                if (mc) comics.push(mc);
            }
            return { comics: comics, maxPage: 1 };
        },
    };

    // ======================= 漫画 =======================
    async loadInfo(id) {
        const cid = String(id);
        const res = await Promise.all([
            this.apiGet(`/api/comic/details/${cid}.bc`),
            this.apiGet(`/api/comic/chapters/${cid}.bc`),
            this.apiGet(`/api/recommend/comic/${cid}.bc`).catch(() => []),
        ]);
        const det = res[0] || {};
        const chs = res[1] || {};
        const recRaw = Array.isArray(res[2]) ? res[2] : [];
        const base = (det.baseInfo) ? det.baseInfo : det;
        const title = String(base.name || det.name || "");
        const cover = String(base.coverUrl || det.coverUrl || "");
        const description = String(base.description || "");
        const statusMap = { serialize: "连载中", finished: "已完结" };
        const regionMap = { cn: "国漫", jp: "日漫", kr: "韩漫" };
        const tags = {};
        const cats = MyNows.splitSlash(base.categores);
        if (cats.length) tags["分类"] = cats;
        const tgs = MyNows.splitSlash(base.tags);
        if (tgs.length) tags["标签"] = tgs;
        if (base.regions) tags["地区"] = [regionMap[base.regions] || String(base.regions)];
        if (base.serializeStatus) tags["状态"] = [statusMap[base.serializeStatus] || String(base.serializeStatus)];
        if (base.authors) tags["作者"] = [String(base.authors)];
        const rawList = Array.isArray(chs.chapters) ? chs.chapters.slice() : [];
        rawList.sort((a, b) => (Number(a.sort) || 0) - (Number(b.sort) || 0));
        const eps = new Map();
        for (let i = 0; i < rawList.length; i++) {
            const c = rawList[i];
            if (!c || !c.id) continue;
            eps.set(String(c.id), String(c.title || ("第" + (i + 1) + "话")));
        }
        const chapters = new Map();
        if (eps.size > 0) chapters.set("正文", eps);
        const recommend = [];
        for (let i = 0; i < recRaw.length; i++) {
            const mc = this.makeComic(recRaw[i]);
            if (mc) recommend.push(mc);
        }
        const score = Number(base.score);
        return new ComicDetails({
            title: title,
            subTitle: String(base.authors || ""),
            cover: cover,
            description: description,
            tags: MyNows.detailTags(tags, "分类", "标签"),
            chapters: chapters,
            recommend: recommend,
            stars: (isFinite(score) && score > 0) ? score / 2 : null,
        });
    }

    // Only metadata is reused. Image requests still get fresh headers.
    _chapterRequests = new Map();
    _recentChapters = new Map();

    async loadEp(comicId, epId) {
        const id = JSON.stringify([String(comicId), String(epId)]);
        const now = Date.now();
        for (const [k, item] of this._recentChapters) {
            if (item.until <= now) this._recentChapters.delete(k);
        }
        const cached = this._recentChapters.get(id);
        if (cached) return { images: cached.images.slice() };
        let request = this._chapterRequests.get(id);
        if (!request) {
            request = this.fetchChapterImages(epId).then(images => {
                if (images.length > 0) {
                    if (this._recentChapters.size >= 4) {
                        this._recentChapters.delete(this._recentChapters.keys().next().value);
                    }
                    this._recentChapters.set(id, {images, until: Date.now() + 90000});
                }
                return images;
            });
            this._chapterRequests.set(id, request);
        }
        try {
            return { images: (await request).slice() };
        } finally {
            if (this._chapterRequests.get(id) === request) this._chapterRequests.delete(id);
        }
    }

    async fetchChapterImages(epId) {
        const d = await this.apiGet(`/api/comic/chapters/image/${String(epId)}.bc`);
        const base = String((d && d.imageBaseUrl) || "").replace(/\/+$/, "");
        const rawList = (d && Array.isArray(d.images)) ? d.images.slice() : [];
        rawList.sort((a, b) => (Number(a.sort) || 0) - (Number(b.sort) || 0));
        const images = [];
        for (let i = 0; i < rawList.length; i++) {
            const im = rawList[i];
            if (!im) continue;
            const rel = String(im.accessUrl || "");
            if (!rel) continue;
            const url = /^https?:\/\//i.test(rel) ? rel : (base + "/" + rel.replace(/^\/+/, ""));
            this._imgKeys[url] = String(im.secretKey || "");
            images.push(url);
        }
        return images;
    }

    // QuickJS 回调与滚动共用主线程。多张图一起到达时，每次处理后
    // 给布局和绘制留出时间。空闲时第一张仍同步返回，不额外复制图片。
    _imageJobs = [];
    _nextImageAt = 0;

    handlePage(data, key) {
        const run = () => {
            const start = Date.now();
            try {
                return MyNows.toAB(MyNows.decryptImage(data, key));
            } finally {
                const end = Date.now();
                this._nextImageAt = end + Math.min(12, Math.max(2, end - start + 3));
            }
        };
        if (typeof setTimeout !== "function" ||
            (!this._imageJobs.length && Date.now() >= this._nextImageAt)) {
            return run();
        }
        return new Promise((resolve, reject) => {
            this._imageJobs.push({ run, resolve, reject });
            if (this._imageJobs.length === 1) this.scheduleImageJob();
        });
    }

    scheduleImageJob() {
        const wait = Math.max(1, Math.min(12, this._nextImageAt - Date.now()));
        setTimeout(() => {
            const job = this._imageJobs.shift();
            try { job.resolve(job.run()); }
            catch (error) { job.reject(error); }
            if (this._imageJobs.length) this.scheduleImageJob();
        }, wait);
    }

    onImageLoad(url, comicId, epId) {
        const u = String(url);
        const key = this._imgKeys[u];
        if (key !== undefined) {
            const headers = MyNows.readerHeaders(MyNows.urlPath(u), MyNows.nowTs());
            // 仅章节图片：让 VeneraX 用 dart:io 发送（rhttp 的 TLS/HTTP2 指纹会被图片 CDN 以 auth_remote 拒绝）。
            // VeneraX 在发请求前会摘掉这个内部标记头；其他客户端忽略即可。
            headers.http_client = "dart:io";
            return {
                headers: headers,
                clientCertificate: MYNOS_MTLS_IDENTITY.clientCertificate,
                clientKey: MYNOS_MTLS_IDENTITY.clientKey,
                // onResponse 必须返回 ArrayBuffer：Dart 侧结果经过 _jsToDart 会变成 Uint8List / List<int>。
                onResponse: (data) => this.handlePage(data, key),
            };
        }
        if (MyNows.isCoverHost(u)) {
            const headers = MyNows.coverHeaders(MyNows.urlPath(u), String(MyNows.nowTs()));
            // 封面和章节图一样走 VeneraX 的共享直连池，避免一次滚动新建大量连接。
            headers.http_client = "dart:io";
            return { headers: headers };
        }
        return {};
    }

    onThumbnailLoad(url) {
        const u = String(url);
        if (MyNows.isCoverHost(u)) {
            const headers = MyNows.coverHeaders(MyNows.urlPath(u), String(MyNows.nowTs()));
            // 内部传输标记由 VeneraX 消费，不会发送给 CDN。
            headers.http_client = "dart:io";
            return { headers: headers };
        }
        return {};
    }

    comic = {
        loadInfo: async (id) => await this.loadInfo(id),
        loadEp: async (comicId, epId) => await this.loadEp(comicId, epId),
        onImageLoad: (url, comicId, epId) => this.onImageLoad(url, comicId, epId),
        onThumbnailLoad: (url) => this.onThumbnailLoad(url),
    };
}
