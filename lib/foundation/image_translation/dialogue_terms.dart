/// Small, local terminology hints for dialogue. Only terms present in the
/// current batch enter the prompt. Never replace substrings in model output.
abstract final class DialogueTerms {
  static const _japanese = {
    '幼なじみ': '青梅竹马',
    '幼馴染': '青梅竹马',
    '先輩': '前辈',
    '後輩': '后辈',
    'お嬢様': '大小姐',
    '生徒会長': '学生会长',
    '委員長': '班长',
    '文化祭': '文化节',
    '部活': '社团活动',
    '魔法少女': '魔法少女',
    '異世界に転生': '转生到异世界',
    '異世界転生': '异世界转生',
    '異世界': '异世界',
    '転生': '转生',
    '魔王': '魔王',
    '勇者': '勇者',
    '冒険者': '冒险者',
    '召喚': '召唤',
    '眷属': '眷属',
    '必殺技': '必杀技',
    '結界': '结界',
    'ダンジョン': '地下城',
    'ギルド': '公会',
    'スキル': '技能',
    'レベルアップ': '升级',
    'ツンデレ': '傲娇',
    'ヤンデレ': '病娇',
    '推し活': '追星活动',
    '同人誌': '同人志',
    'コスプレ': '角色扮演',
    '勘違いしないで': '别误会',
    'しょうがない': '真没办法',
    'お疲れ様': '辛苦了',
    'ただいま！': '我回来了！',
    'おかえり': '欢迎回来',
    'いただきます': '我开动了',
    'ごちそうさま': '多谢款待',
    'ふざけるな': '别开玩笑了',
    '冗談だよ': '开玩笑的',
    'やれやれ': '真是的',
    '嘘でしょ': '不会吧',
    'まさか': '难道',
    'なるほど': '原来如此',
  };
  static const _adult = {
    '成人向け': '成人向',
    '成人指定': '成人限定',
    '年齢制限': '年龄限制',
    '十八禁': '十八禁',
    '官能小説': '情色小说',
    'アダルトビデオ': '成人视频',
    'ラブホテル': '情人旅馆',
    '大人のおもちゃ': '成人用品',
    'ランジェリー': '性感内衣',
    '下着姿': '只穿内衣的样子',
    '勝負下着': '决胜内衣',
    '一夜限り': '一夜情',
    '肉体関係': '肉体关系',
    '愛人関係': '情人关系',
    '浮気相手': '出轨对象',
    '不倫相手': '婚外情对象',
    '寝取られ': '被绿',
    '欲情': '动情',
    '性欲': '性欲',
    '性行為': '性行为',
    '性交': '性交',
    '初体験': '第一次性经历',
    '前戯': '前戏',
    '愛撫': '爱抚',
    '絶頂感': '高潮感',
    'オーガズム': '性高潮',
    '避妊具': '避孕用具',
    '避妊薬': '避孕药',
    'コンドーム': '安全套',
    '避妊': '避孕',
    '妊娠検査薬': '验孕棒',
    '射精': '射精',
    '膣内射精': '体内射精',
    '中出し': '内射',
    '自慰': '自慰',
    'オナニー': '自慰',
    'キスマーク': '吻痕',
    '媚薬': '催情药',
    '性感帯': '敏感带',
    '目隠しプレイ': '蒙眼游戏',
  };
  static const _english = {
    "don't get me wrong": "别误会",
    "you got me wrong": "你误会我了",
    "give me a break": "饶了我吧",
    "cut it out": "住手",
    "knock it off": "别闹了",
    "hold your horses": "别急",
    "hang in there": "坚持住",
    "get a grip": "冷静点",
    "take it easy": "放轻松",
    "leave it to me": "交给我吧",
    "watch out": "小心",
    "you've got to be kidding": "你在开玩笑吧",
    "no way": "不会吧",
    "for real": "真的",
    "what's going on": "怎么回事",
    "what's the matter": "怎么了",
    "never mind": "算了",
    "my bad": "我的错",
    "long time no see": "好久不见",
    "none of your business": "不关你的事",
    "mind your own business": "少管闲事",
    "you bet": "那当然",
    "you wish": "想得美",
    "i'm on it": "我这就去办",
    "i owe you one": "欠你个人情",
    "count me in": "算我一个",
    "childhood friend": "青梅竹马",
    "student council": "学生会",
    "demon lord": "魔王",
    "adventurers' guild": "冒险者公会",
    "level up": "升级",
    "special move": "必杀技",
  };

  static Map<String, String> select(
    String input,
    String target,
    Map<String, String> personal, {
    required bool adult,
  }) {
    final text = input.replaceAll('’', "'");
    final lower = text.toLowerCase();
    final used = <String>[];
    final result = <String, String>{};
    void collect(Map<String, String> entries, {bool english = false}) {
      for (final e in entries.entries) {
        if (result.length >= 10) return;
        final key = e.key.trim().replaceAll('’', "'");
        if (key.isEmpty ||
            key.length > 64 ||
            e.value.isEmpty ||
            e.value.length > 64) {
          continue;
        }
        final normalized = key.toLowerCase();
        final start = lower.indexOf(normalized);
        if (start < 0 || used.any((k) => k.contains(normalized))) continue;
        final end = start + key.length;
        if (end > text.length) continue;
        if (english &&
            ((start > 0 && _latin(lower.codeUnitAt(start - 1))) ||
                (end < lower.length && _latin(lower.codeUnitAt(end))))) {
          continue;
        }
        used.add(normalized);
        result[text.substring(start, end)] = e.value;
      }
    }

    collect(personal);
    if (target == 'zh') {
      collect(_japanese);
      if (adult) collect(_adult);
      collect(_english, english: true);
    }
    return result;
  }

  static bool _latin(int v) => v >= 97 && v <= 122;
}
