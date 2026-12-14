import AimePinyin
import AimeXPC
import AimeUI
import Cocoa
import NaturalLanguage

extension InputSession {
    // MARK: - 刷新与候选

    func refresh() {
        revision &+= 1
        debounceTask?.cancel()
        highestPresentedPage = 0
        selectionWasExplicit = false
        clearTranslation()
        guard !rawBuffer.isEmpty else {
            clearActiveBuffer()
            updateMarkedText()
            rebuildCandidates()
            return
        }
        if convertedFor != rawBuffer { llmConversion = nil }
        localJob?.token.cancel()
        if asynchronousAnalysis {
            let expectedRevision = revision
            let context = localEngineContext()
            engineResult = nil
            candidates = []
            localJob = analysis.submit(raw: rawBuffer, context: context,
                                       fuzzy: preferences().fuzzyRuleIDs, dictionary: dictionary) { [weak self] job, output in
                guard let self, self.revision == expectedRevision, self.localJob === job else { return }
                self.applyLocalAnalysis(output)
            }
            updateMarkedText()
        } else {
            engineResult = engine.analyze(rawBuffer, fuzzyRuleIDs: preferences().fuzzyRuleIDs, context: localEngineContext())
            rebuildCandidates()
            updateMarkedText()
            scheduleConversion()
        }
    }

    func applyLocalAnalysis(_ output: LocalAnalysisCoordinator.Output) {
        localJob = nil
        engine = output.engine
        engineResult = output.result
        rebuildCandidates()
        updateMarkedText()
        scheduleConversion()
    }

    func resolveLocalAnalysis() {
        guard let job = localJob, let output = job.resolve(), localJob === job else { return }
        applyLocalAnalysis(output)
    }

    func rebuildCandidates(preservingVisible: Bool = false) {
        // 翻译态：候选 = 首选译文 + 备选译法 + [原]中文（选原文 = 反悔通道）
        if translationPhase == .shown, let result = translationResult {
            var list = [Candidate(text: result.best, kind: .translation, typedLength: nil)]
            if let alternative = result.alternative, alternative != result.best {
                list.append(Candidate(text: alternative, kind: .translation, typedLength: nil))
            }
            list.append(Candidate(text: translationSource, kind: .translationSource, typedLength: nil))
            candidates = list
            highlighted = 0
            page = 0
            showBar()
            return
        }
        var list: [Candidate] = []
        if !rawBuffer.isEmpty {
            // 简拼领先时（纯声母串，解析靠纠错硬修）AI/整句都基于垃圾切分（nh→"路"），
            // 让位给简拼词：AI 后置到词候选之后，整句不展示
            let abbrLeads = engineResult?.wordCandidates.first?.isAbbreviation == true
            // 用户手动添加的精确全长匹配词（专有名词/自造词）：始终置顶为第 1 候选，不被通用模型覆盖
            let manualExact = engineResult?.wordCandidates.first { word in
                !word.usedFuzzy && !word.isAbbreviation
                    && PinyinEngine.consumedKeyLength(raw: rawBuffer,
                        typedLength: word.typedLength + word.literalPrefix.count) == rawBuffer.count
                    && dictionary.isManual(word.word)
            }
            if let manualExact {
                list.append(Candidate(
                    text: manualExact.literalPrefix + manualExact.word,
                    kind: .word,
                    typedLength: manualExact.typedLength + manualExact.literalPrefix.count
                ))
            }
            if !abbrLeads, llmFresh, let conversion = llmConversion, llmVerdict == .pass {
                if !list.contains(where: { $0.text == conversion.best }) {
                    list.append(Candidate(text: conversion.best, kind: .llmBest, typedLength: nil))
                }
            }
            if !abbrLeads, let local = engineResult?.localSentence,
               !list.contains(where: { $0.text == local }) {
                list.append(Candidate(text: local, kind: .localSentence, typedLength: nil))
            }
            // 与本地首选分歧时，本地首选固定占第 2 位，AI 备选排其后（两者一致时 AI 备选仍占第 2 位）
            if !abbrLeads, llmFresh, let conversion = llmConversion, llmVerdict == .pass,
               let alternative = conversion.alternative,
               !list.contains(where: { $0.text == alternative }),
               llmIsLocal || PinyinVerifier.verify(
                   candidate: alternative, segments: engineResult?.segments ?? []) == .pass {
                list.append(Candidate(text: alternative, kind: .llmAlternative, typedLength: nil))
            }
            // 仲裁降级的 AI 首选紧跟在本地首选之后（第 2 位），保底一键可选、不埋出首屏
            if !abbrLeads, llmFresh, llmVerdict == .demote, let best = llmConversion?.best,
               !list.contains(where: { $0.text == best }) {
                list.append(Candidate(text: best, kind: .llmBest, typedLength: nil))
            }
            // 短输入为精确整词保留首屏位置，避免三条近似整句挤走可直接确认的词。
            let exactWords = engineResult?.wordCandidates.filter { word in
                !word.usedFuzzy && !word.isAbbreviation && word.syllableCount <= 3
                    && PinyinEngine.consumedKeyLength(raw: rawBuffer,
                        typedLength: word.typedLength + word.literalPrefix.count) == rawBuffer.count
            } ?? []
            if !abbrLeads {
                for word in exactWords.prefix(2) {
                    let text = word.literalPrefix + word.word
                    if !list.contains(where: { $0.text == text }) {
                        list.append(Candidate(text: text, kind: .word,
                                              typedLength: word.typedLength + word.literalPrefix.count))
                    }
                }
            }
            // 句级备选：beam 次优路径（首选整句不对时按 2/3 换句，不必退到逐词）
            if !abbrLeads {
                for alternative in engineResult?.localAlternatives ?? []
                where !list.contains(where: { $0.text == alternative }) {
                    list.append(Candidate(text: alternative, kind: .localSentence, typedLength: nil))
                }
            }
            var emojiBudget = 2
            var seenWords = Set(list.map(\.text))
            for word in engineResult?.wordCandidates ?? [] {
                // 词本身可能与 AI/整句候选重复而不再展示，但 emoji 仍要出
                // （weixiao 的"微笑"通常正是 AI 首选——emoji 挂在词条目上会被去重连坐）
                let text = word.literalPrefix + word.word
                let consumed = word.literalPrefix.count + word.typedLength
                if seenWords.insert(text).inserted {
                    list.append(Candidate(text: text, kind: .word, typedLength: consumed))
                }
                if emojiBudget > 0 {
                    for emoji in EmojiTable.emojis(for: word.word).prefix(emojiBudget)
                    where seenWords.insert(word.literalPrefix + emoji).inserted {
                        list.append(Candidate(text: word.literalPrefix + emoji, kind: .emoji, typedLength: consumed))
                        emojiBudget -= 1
                    }
                }
            }
            // 简拼领先时后置的 AI 候选（过验才展示；仲裁后置的也走这里，双重后置取更后）
            if abbrLeads, llmFresh, llmVerdict != .reject, let best = llmConversion?.best,
               !list.contains(where: { $0.text == best }) {
                list.append(Candidate(text: best, kind: .llmBest, typedLength: nil))
            }
            // 若用户 8 秒内刚删掉同拼音的上屏结果，不再把同一个错词放回第 1 位（避免 ye→页 连续撞墙 4 次）
            if let rejected = activeBacktrackRejectedText(for: rawBuffer),
               let first = list.first, first.text == rejected,
               let replacementIndex = list.dropFirst().firstIndex(where: { $0.kind != .raw && $0.text != rejected }) {
                let promoted = list.remove(at: replacementIndex)
                list.insert(promoted, at: 0)
            }
            list.append(Candidate(text: rawBuffer, kind: .raw, typedLength: nil))
        }
        // 用户尚未显式选词/翻页时允许过验的 AI 首选直接进入第 1 页（解决 AI 候选被埋到第 2 页的问题）；
        // 一旦用户已经翻页或移动高亮，严格冻结已展示过的页面编号与当前高亮，防止误选。
        let freezeVisible = preservingVisible && (selectionWasExplicit || page > 0 || highlighted > 0)
        if freezeVisible {
            let existing = Set(candidates.map(\.text))
            let additions = list.filter { !existing.contains($0.text) }
            let insertion = min(candidates.count, (highestPresentedPage + 1) * Self.pageSize)
            candidates.insert(contentsOf: additions, at: insertion)
        } else {
            if preservingVisible, page == 0, !candidates.isEmpty {
                let oldPage0 = candidates.prefix(Self.pageSize).map(\.text)
                let newPage0 = list.prefix(Self.pageSize).map(\.text)
                if oldPage0 != newPage0 {
                    preAISnapshot = (candidates: candidates, changedAt: now(), raw: rawBuffer)
                }
            } else {
                preAISnapshot = nil
            }
            candidates = list
            highlighted = 0
            page = 0
        }
        showBar()
    }

    func activeBacktrackRejectedText(for raw: String) -> String? {
        guard !raw.isEmpty,
              let deleted = lastDeletedCommit,
              deleted.raw == raw,
              now().timeIntervalSince(deleted.date) <= 8.0 else {
            return nil
        }
        return deleted.text
    }

    func showBar() {
        highestPresentedPage = max(highestPresentedPage, page)
        guard presentsUI else { return }
        guard isComposing || predicting, !candidates.isEmpty || !barHint.isEmpty else {
            bar.hide()
            return
        }
        let start = page * Self.pageSize
        let slice = Array(candidates[start ..< min(start + Self.pageSize, candidates.count)])
        let items = slice.enumerated().map { index, candidate in
            CandidateDisplayItem(id: start + index, text: candidate.text, tag: candidate.tag)
        }
        let pageCount = (candidates.count + Self.pageSize - 1) / Self.pageSize
        bar.show(
            items: items,
            highlighted: highlighted,
            pageInfo: barHint.isEmpty ? (pageCount > 1 ? "\(page + 1)/\(pageCount)" : "") : barHint,
            near: caretRect()
        )
        bar.onSelect = { [weak self] index in
            guard let self, self.localJob == nil else { return }
            self.selectCandidate(at: index)
        }
    }

    func caretRect() -> NSRect {
        client()?.caretRect() ?? .zero
    }

    func moveHighlight(_ delta: Int) {
        let start = page * Self.pageSize
        let pageItemCount = min(Self.pageSize, candidates.count - start)
        guard pageItemCount > 0 else { return }
        selectionWasExplicit = true
        preAISnapshot = nil
        highlighted = (highlighted + delta + pageItemCount) % pageItemCount
        showBar()
        updateMarkedText()
    }

    func turnPage(_ delta: Int) {
        let pageCount = (candidates.count + Self.pageSize - 1) / Self.pageSize
        guard pageCount > 1 else { return }
        selectionWasExplicit = true
        preAISnapshot = nil
        page = (page + delta + pageCount) % pageCount
        highlighted = 0
        showBar()
        updateMarkedText()
    }

    func selectCandidate(at index: Int, explicit: Bool = true) {
        guard index >= 0, index < candidates.count else { return }
        selectionWasExplicit = explicit
        page = index / Self.pageSize
        highlighted = index % Self.pageSize
        let candidate = candidates[index]
        logSelection(candidate, index: index)
        switch candidate.kind {
        case .llmBest, .llmAlternative, .localSentence, .raw:
            commitFinal(confirmedText + candidate.text)
        case .translation:
            // 译文覆盖整个组合内容（含 confirmedText），单独提交
            commitFinal(candidate.text, recordLearning: false)
        case .translationSource:
            commitFinal(candidate.text)
        case .word, .emoji:
            partialConfirm(candidate)
        case .prediction:
            commitPrediction(candidate.text)
        }
    }

    static func sanitizeLog(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: "⏎")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\t", with: " ")
    }

    /// 全息单行上屏埋点：同时记录用户输入、最终选择、本地第 1 候选、AI 第 1/2 候选、
    /// AI 置信度分差（margin）、AI 到达距按空格耗时（aiAge）、AI 状态、上下文来源及退格返工标记，
    /// 一眼即可定位第一候选不准的根因。
    func logSelection(_ candidate: Candidate, index: Int) {
        guard !rawBuffer.isEmpty else { return }
        switch candidate.kind {
        case .llmBest, .llmAlternative, .localSentence, .word, .raw:
            let tag = candidate.tag.isEmpty ? "词" : candidate.tag
            logCommit(chosen: candidate.text, tag: tag, position: index + 1, viaPunctuation: false)
        case .emoji, .prediction, .translation, .translationSource:
            break
        }
    }

    func logCommit(chosen: String, tag: String, position: Int?, viaPunctuation: Bool) {
        guard !rawBuffer.isEmpty else { return }
        let ctx = localEngineContext()
        let posLabel = viaPunctuation ? "punct[\(tag)]" : "pos=\(position ?? 1)[\(tag)]"
        let marginText = (llmFresh ? llmMargin : nil).map { String(format: "%.2f", $0) } ?? "-"
        let ageText = (llmFresh ? llmArrivalTime : nil).map { "\(Int(Date().timeIntervalSince($0) * 1000))ms" } ?? "-"
        let host = client()?.bundleIdentifier() ?? "unknown"
        let retryTag: String
        if let deleted = lastDeletedCommit, now().timeIntervalSince(deleted.date) <= 8.0,
           deleted.raw == rawBuffer {
            retryTag = preferences().debugLogContent
                ? " retry=backtrack(prev=\(Self.sanitizeLog(deleted.text)))"
                : " retry=backtrack"
            lastDeletedCommit = nil
        } else {
            retryTag = ""
        }

        if preferences().debugLogContent {
            let localTop = engineResult?.localSentence.map(Self.sanitizeLog) ?? "-"
            let aiTop: String
            if llmFresh, let conv = llmConversion {
                aiTop = Self.sanitizeLog(conv.best) + (conv.alternative.map { "|" + Self.sanitizeLog($0) } ?? "")
            } else {
                aiTop = "-"
            }
            let ctxText = Self.sanitizeLog(String(ctx.suffix(16)))
            log(
                "上屏 raw=\(Self.sanitizeLog(rawBuffer)) chosen=\(Self.sanitizeLog(chosen)) \(posLabel)"
                    + " localTop=\(localTop) aiTop=\(aiTop) margin=\(marginText) aiAge=\(ageText)"
                    + " aiStatus=\(llmStatus) ctxSrc=\(lastContextSource) ctx=「\(ctxText)」 host=\(host)\(retryTag)")
        } else {
            log(
                "上屏 rawLen=\(rawBuffer.count) outLen=\(chosen.count) \(posLabel)"
                    + " margin=\(marginText) aiAge=\(ageText) aiStatus=\(llmStatus)"
                    + " ctxLen=\(ctx.count) ctxSrc=\(lastContextSource) host=\(host)\(retryTag)")
        }
    }

    func partialConfirm(_ candidate: Candidate) {
        guard let typedLength = candidate.typedLength else { return }
        let keyLength = PinyinEngine.consumedKeyLength(raw: rawBuffer, typedLength: typedLength)
        guard keyLength > 0 else { return }
        let consumedKeys = String(rawBuffer.prefix(keyLength))
        confirmedStack.append(ConfirmedSegment(text: candidate.text, keys: consumedKeys, source: .pinyin,
                                                explicitlySelected: selectionWasExplicit))
        let remaining = String(rawBuffer.dropFirst(keyLength))
        clearActiveBuffer()
        rawBuffer = remaining
        if rawBuffer.isEmpty {
            commitFinal(confirmedText)
        } else {
            refresh()
        }
    }

}
