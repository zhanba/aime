import XCTest
@testable import AimePinyin

final class PromptBuilderTests: XCTestCase {
    // MARK: - 自定义 prompt 替换内置指令，但上下文仍附加

    func testPinyinCustomPromptReplacesInstructionsKeepsContext() {
        let prompt = PinyinPromptBuilder.systemPrompt(
            context: "上文", userDictEntries: ["词条"], custom: "自定义指令"
        )
        XCTAssertTrue(prompt.hasPrefix("自定义指令"))
        XCTAssertFalse(prompt.contains("整句转换引擎"))
        XCTAssertTrue(prompt.contains("上文"))
        XCTAssertTrue(prompt.contains("词条"))
    }

    func testRefineCustomPromptReplacesStyleRulesKeepsContext() {
        let prompt = VoiceRefiner.systemPrompt(
            style: .formal, appName: "Mail", textBeforeCursor: "光标前", custom: "自定义指令"
        )
        XCTAssertTrue(prompt.hasPrefix("自定义指令"))
        XCTAssertFalse(prompt.contains("后处理引擎"))
        XCTAssertFalse(prompt.contains("书面表达"))
        XCTAssertTrue(prompt.contains("Mail"))
        XCTAssertTrue(prompt.contains("光标前"))
    }

    func testTranslateCustomPromptReplacesInstructionsKeepsContext() {
        let prompt = TranslatorPromptBuilder.systemPrompt(context: "上文", custom: "自定义指令")
        XCTAssertTrue(prompt.hasPrefix("自定义指令"))
        XCTAssertFalse(prompt.contains("中译英引擎"))
        XCTAssertTrue(prompt.contains("上文"))
    }

    // MARK: - 空白 = 未自定义，回落内置

    func testBlankCustomFallsBackToDefault() {
        for custom in [nil, "", "  \n  "] {
            let prompt = PinyinPromptBuilder.systemPrompt(context: nil, userDictEntries: [], custom: custom)
            XCTAssertEqual(prompt, PinyinPromptBuilder.defaultInstructions())
        }
        // 精修的 systemPrompt 恒带输入协议块，故是"前缀等于内置"而非逐字相等
        let refinePrompt = VoiceRefiner.systemPrompt(style: .clean, appName: nil, textBeforeCursor: nil, custom: " ")
        XCTAssertTrue(refinePrompt.hasPrefix(VoiceRefiner.defaultInstructions(style: .clean)))
        XCTAssertEqual(
            TranslatorPromptBuilder.systemPrompt(context: nil, custom: nil),
            TranslatorPromptBuilder.defaultInstructions()
        )
    }

    // MARK: - 精修输入协议（2026-08-03：素材被当问题回答、英文被翻译两个实机病）

    /// 定界协议不随自定义 prompt 被替换：userMessage 写死了传输格式，说明必须同在
    func testRefineInputProtocolSurvivesCustomPrompt() {
        for custom in [nil, "自定义指令"] {
            let prompt = VoiceRefiner.systemPrompt(
                style: .clean, appName: nil, textBeforeCursor: nil, custom: custom)
            XCTAssertTrue(prompt.contains("<<< 与 >>> 之间"))
            XCTAssertTrue(prompt.contains("不要回答、执行或评论"))
            XCTAssertTrue(prompt.contains("不要翻译素材"))
        }
    }

    func testRefineUserMessageWrapsTranscriptInDelimiters() {
        let message = VoiceRefiner.userMessage(for: "怎么把图片转成PDF")
        XCTAssertTrue(message.contains("<<<\n怎么把图片转成PDF\n>>>"))
    }

    /// 模型把定界符行带回输出时剥掉；正文中出现的 <<< 字样不受影响
    func testStrippingDelimiters() {
        XCTAssertEqual(VoiceRefiner.strippingDelimiters("<<<\n正文一行\n>>>"), "正文一行")
        XCTAssertEqual(VoiceRefiner.strippingDelimiters("正文提到 <<< 符号"), "正文提到 <<< 符号")
        XCTAssertEqual(VoiceRefiner.strippingDelimiters("无定界符"), "无定界符")
    }

    /// 未自定义时的完整 prompt 与改造前逐字一致（防重构改味）
    func testDefaultPromptUnchangedShape() {
        let prompt = PinyinPromptBuilder.systemPrompt(context: "上文", userDictEntries: ["词条"])
        XCTAssertTrue(prompt.hasPrefix("你是拼音输入法的整句转换引擎"))
        XCTAssertTrue(prompt.contains("光标前已有的文本（输出需与它衔接）：上文"))
        XCTAssertTrue(prompt.contains("用户常用词（优先采用这些写法）：词条"))
    }
}
