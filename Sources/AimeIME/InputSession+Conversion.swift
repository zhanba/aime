import AimePinyin
import AimeXPC
import AimeUI
import Cocoa
import NaturalLanguage

extension InputSession {
    // MARK: - LLM（180ms 防抖 + 回验）

    func scheduleConversion() {
        guard automaticallyConverts, preferences().pinyinAIEnabled else {
            debounceTask?.cancel()
            llmStatus = preferences().pinyinAIEnabled ? "manual" : "disabled"
            return
        }
        let snapshot = rawBuffer
        let revision = self.revision
        llmStatus = "debounce"
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            await self?.convertNow(snapshot, revision: revision)
        }
    }

    /// 本地 LLM 置顶仲裁：
    /// 1. 无上下文短输入（≤3 音节）：不在本地句引擎 beam 前 2 名，或与首选分歧且置信分差 < 1.0 → 降级；
    /// 2. 有上下文短输入（半句续打，≤3 音节）：与本地首选分歧且模型低把握时降级——
    ///    不在 beam 前 2 名且 margin < 1.5（拦截 王敲/试纱/培乐/坂本 类怪词），或 margin < 0.8（拦截 50/50 盲猜翻盘）。
    /// 长句（≥4 音节）不设门禁：LLM 整句收益大量来自 beam 之外。
    func shouldDemoteLocalTop(_ sentence: String, context: String, margin: Double? = nil) -> Bool {
        guard let engineResult else { return false }
        let syllableCount = engineResult.segments.reduce(0) { sum, segment in
            if case .pinyin(let syllables) = segment.kind { return sum + syllables.count }
            return sum
        }
        guard (1 ... 3).contains(syllableCount) else { return false }
        let top2 = engineResult.localNBest.prefix(2)
        guard !top2.isEmpty else { return false }
        let localTop = engineResult.localSentence ?? top2.first
        if sentence == localTop { return false }

        if !Self.hasDecodableContext(context) {
            if !top2.contains(sentence) { return true }
            if let margin, margin < 1.0 { return true }
            return false
        }
        if let margin {
            if !top2.contains(sentence), margin < 1.5 { return true }
            if margin < 0.8 { return true }
        }
        return false
    }

    @MainActor
    func convertNow(_ snapshot: String, revision: UInt64) async {
        guard preferences().pinyinAIEnabled,
              revision == self.revision, !Task.isCancelled,
              snapshot == rawBuffer, !snapshot.isEmpty, !voiceRecording else { return }
        // 本地拼音 LLM（daemon 常驻，约束解码）：纯本地推理，不受 pureLocalMode/
        // 屏蔽应用限制；成功即替代云端，失败静默降级到下面的云端路径
        if conversionProvider != nil || (preferences().localLLMEnabled && Self.daemonAvailable) {
            let fuzzyIDs = Array(preferences().fuzzyRuleIDs)
            // 上下文条件解码：推理纯本地，但读屏/缓冲尊重按应用屏蔽；已确认段始终可用。
            // 必须用组合开始时的读屏缓存（与本地引擎同源）：转换发生在组合中途，此刻
            // 宿主输入框里躺着我们自己的 marked text，现读屏会把正在打的拼音错乱地
            // 读回来（「，oukoabd」= baokuo 的自回声），白占 24 字符上下文窗口。
            let localContext = localEngineContext()
            // 残片上下文（凑不出两个连续汉字）按裸解处理：不喂解码器，
            // 同时让下面的短输入置顶仲裁生效（脏上下文比无上下文更毒）。
            let decodeContext = Self.hasQualityContext(localContext) ? localContext : nil
            // 取 2 条：评测（2026-07-25，三套整句集）显示正确答案落在第 2 条能再拿
            // +2.0~4.5pp（调参 84.1→88.6、开发 68.1→72.3、盲测 66.0→68.0），第 3 条
            // 起边际趋零（+0~0.8pp），不值候选栏一格。两条同出一次 beam，无额外延迟。
            llmStatus = "pending"
            let sentences: [String]
            let topMargin: Double?
            let elapsedMs: Int
            let queryStatus: String
            if let conversionProvider {
                // 只替换传输层，回验、代次检查与 UI 发布仍走生产路径。
                let began = Date()
                let result = await conversionProvider(snapshot, decodeContext ?? "")
                elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
                sentences = result.map { [$0.best] + ($0.alternative.map { [$0] } ?? []) } ?? []
                topMargin = nil
                queryStatus = sentences.isEmpty ? "empty" : "ok"
            } else {
                let detailed = await Self.daemonClient.convertPinyinTopKDetailed(
                    raw: snapshot, fuzzyRuleIDs: fuzzyIDs, context: decodeContext, limit: 2)
                sentences = detailed.sentences
                topMargin = detailed.topMargin
                elapsedMs = detailed.elapsedMs
                queryStatus = detailed.status
            }
            if let sentence = sentences.first, !sentence.isEmpty {
                guard revision == self.revision, !Task.isCancelled, preferences().pinyinAIEnabled,
                      snapshot == rawBuffer, !voiceRecording else { return }
                let alternative = sentences.dropFirst().first.flatMap {
                    $0.isEmpty || $0 == sentence ? nil : $0
                }
                llmConversion = PinyinConversion(best: sentence, alternative: alternative)
                llmIsLocal = true
                convertedFor = snapshot
                llmMargin = topMargin
                llmArrivalTime = Date()
                // 约束解码逐字来自拼音格子，读音免回验；短输入结合上下文与置信度分差做置顶仲裁
                llmTopDemoted = shouldDemoteLocalTop(sentence, context: decodeContext ?? "", margin: topMargin)
                llmVerdict = llmTopDemoted ? .demote : .pass
                llmStatus = llmTopDemoted ? "demoted" : "ready"
                let marginText = topMargin.map { String(format: "%.2f", $0) } ?? "-"
                if preferences().debugLogContent {
                    let out = Self.sanitizeLog(sentence) + (alternative.map { "|" + Self.sanitizeLog($0) } ?? "")
                    let ctxText = Self.sanitizeLog(String(localContext.suffix(16)))
                    log(
                        "解码 raw=\(Self.sanitizeLog(snapshot)) out=\(out) margin=\(marginText) cost=\(elapsedMs)ms"
                            + " src=local demoted=\(llmTopDemoted) naked=\(decodeContext == nil)"
                            + " ctxSrc=\(lastContextSource) ctx=「\(ctxText)」")
                } else {
                    log(
                        "解码 rawLen=\(snapshot.count) outLen=\(sentence.count) alts=\(alternative == nil ? 0 : 1)"
                            + " margin=\(marginText) cost=\(elapsedMs)ms src=local"
                            + " ctxLen=\(localContext.count) ctxSrc=\(lastContextSource) naked=\(decodeContext == nil) demoted=\(llmTopDemoted)")
                }
                guard translationPhase == .none else { return }
                rebuildCandidates(preservingVisible: true)
                updateMarkedText()
                return
            }
            guard revision == self.revision, !Task.isCancelled,
                  preferences().pinyinAIEnabled, snapshot == rawBuffer else { return }
            llmStatus = queryStatus
            if queryStatus != "cancelled" && queryStatus != "superseded" {
                if preferences().debugLogContent {
                    log("解码未命中 raw=\(Self.sanitizeLog(snapshot)) cost=\(elapsedMs)ms src=local status=\(queryStatus) ctxSrc=\(lastContextSource)")
                } else {
                    log("解码未命中 rawLen=\(snapshot.count) cost=\(elapsedMs)ms src=local status=\(queryStatus) ctxSrc=\(lastContextSource)")
                }
            }
        }
        guard conversionProvider == nil else { return }
        // 隐私：纯本地模式 / 屏蔽应用内不发 LLM，本地整句照常工作
        guard !preferences().pureLocalMode, !clientBlocked else { return }
        let config = SharedConfig.loadLLMConfig()
        guard !config.apiKey.isEmpty else { return }
        // 与本地路径同理：组合中途现读屏会读回自己的 marked text，用组合开始的缓存
        let context = localEngineContext()
        llmStatus = "pending_cloud"
        let cloudBegan = Date()
        do {
            let result = try await PinyinConverter().convert(
                raw: snapshot,
                segments: engineResult?.segments ?? PinyinSegmenter.segment(snapshot),
                context: context.isEmpty ? nil : context,
                userDictEntries: dictionary.topEntries(),
                config: config,
                boundaryAlternatives: engineResult?.boundaryAlternatives ?? []
            )
            guard revision == self.revision, !Task.isCancelled, preferences().pinyinAIEnabled,
                  snapshot == rawBuffer, !voiceRecording else { return }
            let cloudMs = Int(Date().timeIntervalSince(cloudBegan) * 1000)
            llmConversion = result
            convertedFor = snapshot
            llmMargin = nil
            llmArrivalTime = Date()
            llmVerdict = PinyinVerifier.verify(
                candidate: result.best, segments: engineResult?.segments ?? []
            )
            llmTopDemoted = false
            llmIsLocal = false
            llmStatus = llmVerdict == .pass ? "ready_cloud" : "cloud_\(llmVerdict)"
            if preferences().debugLogContent {
                let out = Self.sanitizeLog(result.best) + (result.alternative.map { "|" + Self.sanitizeLog($0) } ?? "")
                let ctxText = Self.sanitizeLog(String(context.suffix(16)))
                log("解码 raw=\(Self.sanitizeLog(snapshot)) out=\(out) margin=- cost=\(cloudMs)ms src=cloud verdict=\(llmVerdict) ctxSrc=\(lastContextSource) ctx=「\(ctxText)」")
            } else {
                log("解码 rawLen=\(snapshot.count) outLen=\(result.best.count) cost=\(cloudMs)ms src=cloud verdict=\(llmVerdict) ctxLen=\(context.count)")
            }
            // 翻译态中只存结果不动 UI（避免打断译文候选浏览），退出翻译态时自然生效
            guard translationPhase == .none else { return }
            // 已展示过的页面保持编号稳定；AI 只补充到尚未浏览的位置。
            rebuildCandidates(preservingVisible: true)
            updateMarkedText()
        } catch {
            guard revision == self.revision, !Task.isCancelled, snapshot == rawBuffer else { return }
            llmStatus = "cloud_failed"
            let cloudMs = Int(Date().timeIntervalSince(cloudBegan) * 1000)
            if preferences().debugLogContent {
                log("解码未命中 raw=\(Self.sanitizeLog(snapshot)) cost=\(cloudMs)ms src=cloud status=error:\(error.localizedDescription)")
            } else {
                log("解码未命中 rawLen=\(snapshot.count) cost=\(cloudMs)ms src=cloud status=error")
            }
        }
    }

}
