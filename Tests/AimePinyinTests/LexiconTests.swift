import XCTest
@testable import AimePinyin

final class LexiconTests: XCTestCase {
    /// 用小词库 fixture 编译→加载→查询→造句 全链路
    var lexiconURL: URL!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aime-lexicon-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dict = dir.appendingPathComponent("mini.dict.yaml")
        try """
        # mini fixture
        ...
        你	ni	80000
        好	hao	60000
        是	shi	900000
        届	jie	3000
        你好	ni hao	50000
        世界	shi jie	90000
        今天	jin tian	100000
        下午	xia wu	60000
        开会	kai hui	30000
        中国	zhong guo	200000
        金	jin	40000
        天	tian	50000
        下	xia	70000
        午	wu	9000
        开	kai	50000
        会	hui	80000
        中	zhong	90000
        国	guo	60000
        方案	fang an	50000
        反感	fan gan	9000
        方	fang	40000
        安	an	30000
        反	fan	35000
        感	gan	25000
        删除	shan chu	40000
        按钮	an niu	30000
        山川	shan chuan	8000
        牛	niu	30000
        中继	zhong ji	342
        总计	zong ji	1700
        种	zhong	21000
        坏音节	bad syl	1
        """.write(to: dict, atomically: true, encoding: .utf8)
        lexiconURL = dir.appendingPathComponent("lexicon.bin")
        let (kept, dropped) = try Lexicon.compile(rimeDicts: [dict], to: lexiconURL)
        XCTAssertEqual(kept, 31)
        XCTAssertEqual(dropped, 1) // "bad syl" 非法音节被过滤
    }

    func testPersistentTermsUseStrongerEvidenceThanSessionHints() {
        let text = "请 review 这个 API，调用 getValue，再用 iOS 打开 DeepSeek。"
        XCTAssertEqual(Set(TermExtractor.learnableNames(in: text)), ["iOS", "DeepSeek"])
        XCTAssertTrue(TermExtractor.learnableNames(in: "https://example.com/DeepSeek").isEmpty)
    }

    func testAbbrMatches() throws {
        let lexicon = try XCTUnwrap(Lexicon(url: lexiconURL))
        XCTAssertFalse(lexicon.isLegacyFormat)
        // "nh" → 你好（首字母简拼，按权重降序）
        XCTAssertEqual(lexicon.abbrMatches(key: "nh").map(\.word), ["你好"])
        // "sj" → 世界；"jt" → 今天
        XCTAssertEqual(lexicon.abbrMatches(key: "sj").first?.word, "世界")
        XCTAssertEqual(lexicon.abbrMatches(key: "jt").first?.word, "今天")
        // zh/ch/sh 变体："sc" 与 "shch" 都命中 删除(shan chu 40000)/山川(shan chuan 8000)，权重降序
        XCTAssertEqual(lexicon.abbrMatches(key: "sc").map(\.word), ["删除", "山川"])
        XCTAssertEqual(lexicon.abbrMatches(key: "shch").map(\.word), ["删除", "山川"])
        // 单字词不入简拼索引
        XCTAssertTrue(lexicon.abbrMatches(key: "n").isEmpty)
        XCTAssertTrue(lexicon.abbrMatches(key: "zzz").isEmpty)
    }

    func testAbbrEngineCandidates() throws {
        let engine = PinyinEngine(lexiconURL: lexiconURL)
        // 纯简拼串：无全拼解析，简拼词直接成为词候选
        let result = engine.analyze("nh")
        XCTAssertEqual(result.wordCandidates.first?.word, "你好")
        XCTAssertEqual(result.wordCandidates.first?.typedLength, 2)
        // 可全拼解析的串不受影响
        let full = engine.analyze("nihao")
        XCTAssertEqual(full.wordCandidates.first?.word, "你好")
    }

    func testExactAndPrefixQuery() throws {
        let lexicon = try XCTUnwrap(Lexicon(url: lexiconURL))
        XCTAssertEqual(lexicon.entryCount, 31)
        XCTAssertEqual(lexicon.exactMatches(key: "shi jie").map(\.word), ["世界"])
        XCTAssertTrue(lexicon.hasPrefix(key: "jin"))       // 金 / 今天
        XCTAssertTrue(lexicon.hasPrefix(key: "jin tian"))
        XCTAssertFalse(lexicon.hasPrefix(key: "jin tia"))  // 非音节边界
        XCTAssertFalse(lexicon.hasPrefix(key: "zzz"))
    }

    func testViterbiPrefersWords() throws {
        let lexicon = try XCTUnwrap(Lexicon(url: lexiconURL))
        let composer = SentenceComposer(lexicon: lexicon)
        let segments = PinyinSegmenter.segment("nihaoshijie")
        guard case .pinyin(let syllables) = segments[0].kind else { return XCTFail() }
        // 尽管"是"权重远超"世界"，λ+单字抑制应让整词获胜
        XCTAssertEqual(composer.compose(syllables: syllables), "你好世界")
    }

    func testViterbiWithDeletionRepair() throws {
        let lexicon = try XCTUnwrap(Lexicon(url: lexiconURL))
        let composer = SentenceComposer(lexicon: lexicon)
        let segments = PinyinSegmenter.segment("zhngguo")
        guard case .pinyin(let syllables) = segments[0].kind else { return XCTFail() }
        // zhng 的修复假设含 zhong；词库中 中国 权重高 → 本地层即可修对
        XCTAssertEqual(composer.compose(syllables: syllables), "中国")
    }

    func testEngineEndToEnd() throws {
        let engine = PinyinEngine(lexiconURL: lexiconURL)
        let result = engine.analyze("jintianxiawukaihui")
        XCTAssertEqual(result.localSentence, "今天下午开会")
        XCTAssertEqual(result.wordCandidates.first?.word, "今天")
        // 词消耗按键长度映射（今天 = jin+tian = 7 键）
        let first = try XCTUnwrap(result.wordCandidates.first)
        XCTAssertEqual(first.typedLength, 7)
        XCTAssertEqual(PinyinEngine.consumedKeyLength(raw: "jintianxiawukaihui", typedLength: first.typedLength), 7)
        // 分隔符计入消耗（jin'tian → 8 键）
        XCTAssertEqual(PinyinEngine.consumedKeyLength(raw: "jin'tianxiawu", typedLength: 7), 8)
        XCTAssertEqual(PinyinEngine.consumedKeyLength(raw: "jin'tian'xiawu", typedLength: 7), 9)
        XCTAssertEqual(PinyinEngine.consumedKeyLength(raw: "jin'tian'", typedLength: 7), 9)
    }

    func testSyllableSplitAmbiguityReachable() throws {
        // shanchuanniu：主切分 shan|chuan|niu（音节数更少必胜），
        // 删除按钮需要 chuan 拆成 chu|an 的变体路径
        let engine = PinyinEngine(lexiconURL: lexiconURL)
        let result = engine.analyze("shanchuanniu")
        let words = result.wordCandidates.map(\.word)
        XCTAssertTrue(words.contains("删除"), "\(words)")
        XCTAssertTrue(result.boundaryAlternatives.contains("shan chu an niu"), "\(result.boundaryAlternatives)")
        // 部分上屏「删除」只消耗 shanchu 7 键，剩 anniu
        let shanchu = try XCTUnwrap(result.wordCandidates.first { $0.word == "删除" })
        XCTAssertEqual(shanchu.typedLength, 7)
        XCTAssertEqual(result.localSentence, "删除按钮", "词库若含 按钮 应整句修对")
    }

    func testBoundaryAmbiguityReachable() throws {
        // fangan：词候选与本地整句要能同时触达两种切法（方案权重更高应胜出）
        let engine = PinyinEngine(lexiconURL: lexiconURL)
        let result = engine.analyze("fangan")
        let words = result.wordCandidates.map(\.word)
        XCTAssertTrue(words.contains("方案"), "\(words)")
        XCTAssertTrue(words.contains("反感"), "\(words)")
        XCTAssertEqual(result.localSentence, "方案")
        XCTAssertTrue(result.boundaryAlternatives.contains("fang an"))
    }

    func testDisplayRankExactBeatsFuzzyAndSingles() throws {
        // 实机反馈：zhongji 打不出 中继——被模糊音词（总计 zong ji，权重 5 倍）
        // 和高频单字（种，权重 60 倍）压到第二页外。展示排序精确整词优先
        let engine = PinyinEngine(lexiconURL: lexiconURL)
        let result = engine.analyze("zhongji")
        let words = result.wordCandidates.map(\.word)
        XCTAssertEqual(words.first, "中继", "\(words)")
        let zhongji = try XCTUnwrap(words.firstIndex(of: "中继"))
        let zongji = try XCTUnwrap(words.firstIndex(of: "总计"), "模糊音词仍应可达 \(words)")
        XCTAssertLessThan(zhongji, zongji)
        let single = try XCTUnwrap(words.firstIndex(of: "种"))
        XCTAssertLessThan(zhongji, single)
    }

    func testLocalAlternativesExposeSecondBest() throws {
        // fangan 两种切法都是合法词：首选 方案（权重高），反感 应出现在句级备选
        let engine = PinyinEngine(lexiconURL: lexiconURL)
        let result = engine.analyze("fangan")
        XCTAssertEqual(result.localSentence, "方案")
        XCTAssertTrue(result.localAlternatives.contains("反感"), "\(result.localAlternatives)")
        XCTAssertFalse(result.localAlternatives.contains("方案"), "备选不应重复首选")
    }

    func testUserScorePersonalizesSentenceAndCandidates() throws {
        let engine = PinyinEngine(lexiconURL: lexiconURL)
        // 默认关：不随机器上的 userdict 漂移
        XCTAssertEqual(engine.analyze("fangan").localSentence, "方案")
        // 注入用户评分：常选"反感"后整句与词候选都应翻转
        engine.userScoreProvider = { $0 == "反感" ? 100 : 0 }
        let personalized = engine.analyze("fangan")
        XCTAssertEqual(personalized.localSentence, "反感")
        XCTAssertEqual(personalized.wordCandidates.first?.word, "反感")
        // 关掉恢复原判
        engine.userScoreProvider = nil
        XCTAssertEqual(engine.analyze("fangan").localSentence, "方案")
    }

    func testEngineWithoutLexiconDegrades() {
        let engine = PinyinEngine(lexiconURL: URL(fileURLWithPath: "/nonexistent"))
        let result = engine.analyze("nihao")
        XCTAssertNil(result.localSentence)
        XCTAssertTrue(result.wordCandidates.isEmpty)
        XCTAssertFalse(result.segments.isEmpty)
    }

    func testExplicitBoundariesAndPartialWordCompletion() {
        let engine = PinyinEngine(lexiconURL: lexiconURL, gramURL: URL(fileURLWithPath: "/nonexistent"))
        XCTAssertEqual(engine.analyze("fan'gan", fuzzyRuleIDs: []).localSentence, "反感")
        XCTAssertEqual(engine.analyze("nih", fuzzyRuleIDs: []).localSentence, "你好")
        XCTAssertEqual(engine.analyze("jint", fuzzyRuleIDs: []).localSentence, "今天")
        let mixed = engine.analyze("APInihao", fuzzyRuleIDs: [])
        XCTAssertEqual(mixed.wordCandidates.first?.word, "你好")
        XCTAssertEqual(mixed.wordCandidates.first?.literalPrefix, "API")
    }

    func testPersonalWordAbsentFromStaticLexiconIsSearchableAndPersists() throws {
        let url = lexiconURL.deletingLastPathComponent().appendingPathComponent("personal.json")
        let dictionary = UserDictionary(fileURL: url)
        dictionary.record("你好中国", source: "manual", pinyinKey: "ni hao zhong guo")
        dictionary.record("你", source: "pinyin", weight: 2)
        let restored = UserDictionary(fileURL: url)
        XCTAssertGreaterThan(restored.score(of: "你"), 0)
        let engine = PinyinEngine(lexiconURL: lexiconURL, gramURL: URL(fileURLWithPath: "/nonexistent"))
        engine.userDictionary = restored
        XCTAssertEqual(engine.analyze("nihaozhongguo", fuzzyRuleIDs: []).localSentence, "你好中国")
        XCTAssertTrue(engine.analyze("nhzg", fuzzyRuleIDs: []).wordCandidates.contains { $0.word == "你好中国" })
        restored.remove("你好中国")
        XCTAssertFalse(engine.analyze("nihaozhongguo", fuzzyRuleIDs: []).wordCandidates.contains { $0.word == "你好中国" })
    }

    func testManualDictionaryUsesWordReadingsAndPreservesUmlaut() {
        let dictionary = UserDictionary(fileURL: lexiconURL.deletingLastPathComponent().appendingPathComponent("readings.json"))
        dictionary.record("银行", source: "manual")
        dictionary.record("女儿", source: "manual")
        XCTAssertTrue(dictionary.pinyinMatches("yin hang").contains { $0.word == "银行" })
        XCTAssertTrue(dictionary.pinyinMatches("nv er").contains { $0.word == "女儿" })
    }

    /// 热词自动挑专有词：高频常用词（你好/今天/的）与可拆成已知词的短语不入选。
    func testHotwordsSkipCommonWordsAndPhrases() throws {
        let lexicon = try XCTUnwrap(Lexicon(url: lexiconURL))
        let dictionary = UserDictionary(fileURL: lexiconURL.deletingLastPathComponent().appendingPathComponent("hot.json"))
        dictionary.record("你好", source: "pinyin", weight: 50)        // 基础词库常用词
        dictionary.record("今天开会", source: "pinyin", weight: 40)    // 可拆成 今天+开会 的短语
        dictionary.record("你看下", source: "pinyin", weight: 30)      // 含虚字
        dictionary.record("the", source: "pinyin", weight: 30)        // 英文虚词
        dictionary.record("agent", source: "pinyin", weight: 20)      // 中英混说术语
        dictionary.record("嘉信", source: "pinyin", weight: 5)         // 未登录且拆不出词
        dictionary.record("牛安", source: "pinyin", weight: 1)         // 未登录但只用过一次
        dictionary.record("张一鸣", source: "term")                   // NER 名字
        dictionary.record("块存储", source: "manual")                 // 手动词
        let hot = dictionary.hotwords(10, lexicon: lexicon)
        XCTAssertEqual(hot, ["块存储", "张一鸣", "嘉信"])
        // NER 再次命中时升级来源，手动词保持手动
        dictionary.record([.init("你好", source: "term"), .init("块存储", source: "term")], source: "pinyin")
        let sources = Dictionary(uniqueKeysWithValues: dictionary.allEntries.map { ($0.text, $0.source) })
        XCTAssertEqual(sources["你好"], "term")
        XCTAssertEqual(sources["块存储"], "manual")
    }

    func testHotwordsPreferConfirmedNamesOverFrequentTyping() throws {
        let lexicon = try XCTUnwrap(Lexicon(url: lexiconURL))
        let url = lexiconURL.deletingLastPathComponent().appendingPathComponent("voice-terms.json")
        let dictionary = UserDictionary(fileURL: url)
        dictionary.record([
            .init("的", weight: 500), .init("今天", pinyinKey: "jin tian", weight: 200),
            .init("方案", pinyinKey: "fan gan", weight: 90), // 历史注音与基础词库不同
            .init("一个", weight: 100), .init("background", weight: 80), .init("review", weight: 60),
            .init("PR", weight: 40), .init("UI", weight: 30), .init("DeepSeek", weight: 3),
            .init("DEEPSEEK", weight: 2), .init("张一鸣", source: "term"), .init("沈砚")
        ], source: "pinyin")
        dictionary.record("沈砚", source: "manual")
        dictionary.record("沈砚", source: "voice")
        let restored = UserDictionary(fileURL: url)
        XCTAssertTrue(restored.isManual("沈砚"))
        XCTAssertEqual(restored.hotwords(2, lexicon: lexicon), ["沈砚", "张一鸣"])
        XCTAssertEqual(restored.hotwords(16, lexicon: lexicon), ["沈砚", "张一鸣", "DeepSeek", "PR", "UI"])
        XCTAssertEqual(restored.topEntries(1), ["的"])
    }

    func testTermExtractorFindsLatinTermsAndNames() {
        let zh = TermExtractor.terms(in: "我和张一鸣聊了 agent 和 Qwen3-ASR 的接入，ok 详见 https://example.com/foo")
        XCTAssertTrue(zh.contains("agent"))
        XCTAssertTrue(zh.contains("Qwen3-ASR"))
        XCTAssertTrue(zh.contains("张一鸣"))
        XCTAssertFalse(zh.contains("ok"))
        XCTAssertFalse(zh.contains { $0.contains("example") })
        // 纯英文文本只认形态明显的术语
        let en = TermExtractor.terms(in: "please review the SwiftUI layout on iOS today", includeNames: false)
        XCTAssertEqual(Set(en), ["SwiftUI", "iOS"])
        XCTAssertEqual(TermExtractor.merge([["API", "agent"], ["api", "PR"]], limit: 3), ["API", "agent", "PR"])
    }

    func testMultiSyllableContextGramDoesNotTearApartIntactWord() throws {
        let dir = lexiconURL.deletingLastPathComponent()
        let lexURL = dir.appendingPathComponent("ctx-lex.bin")
        let gramURL = dir.appendingPathComponent("ctx-gram.bin")
        let rime = """
        ...
        与\tyu\t10000
        烂\tlan\t5000
        预览\tyu lan\t8000
        交\tjiao\t500
        叫\tjiao\t5000
        """
        let rimeURL = dir.appendingPathComponent("ctx.dict.yaml")
        try rime.write(to: rimeURL, atomically: true, encoding: .utf8)
        _ = try Lexicon.compile(rimeDicts: [rimeURL], to: lexURL)
        // 「一些与」强搭配（log 频 22.0）不应拆碎 2 音节整词「预览」；单音节「提交」仍应把「交」顶过「叫」
        try GramModel.compile(entries: [("一些与", 220_000), ("提交", 200_000)], to: gramURL)

        let engine = PinyinEngine(lexiconURL: lexURL, gramURL: gramURL)
        XCTAssertEqual(engine.analyze("yulan", fuzzyRuleIDs: [], context: "能给出一些").localSentence, "预览")
        XCTAssertEqual(engine.analyze("jiao", fuzzyRuleIDs: [], context: "提").localSentence, "交")
    }

    func testUserDictionaryUnlearnRevertsSelectedButKeepsManual() {
        let url = lexiconURL.deletingLastPathComponent().appendingPathComponent("unlearn.json")
        let dictionary = UserDictionary(fileURL: url)
        dictionary.record("与烂", source: "selected", pinyinKey: "yu lan", weight: 2)
        dictionary.record("自造词", source: "manual", pinyinKey: "zi zao ci", weight: 1)
        XCTAssertGreaterThan(dictionary.score(of: "与烂"), 0)

        dictionary.unlearn([("与烂", 2), ("自造词", 2)])
        XCTAssertEqual(dictionary.score(of: "与烂"), 0)
        XCTAssertTrue(dictionary.pinyinMatches("yu lan").isEmpty)
        XCTAssertTrue(dictionary.isManual("自造词"))
    }
}
