import Foundation

/// Built-in calibration samples (step 2d.6 C, methodology fix). The
/// out-of-library list is deliberately everyday small talk (weather /
/// cooking / directions / health ...) — topics a personal knowledge base
/// should not hold answers for. ≥30 natural zh/ja/en questions (the fix
/// removed the artificial spacing and mixed-script artifacts of v1); users
/// can override with `calibrate --in … --out …`. The report always shows
/// the measured distributions, so a bad assumption stays visible.
enum CalibrationSamples {
    static let outOfLibrary: [String] = [
        // zh (12)
        "今天的天气怎么样",
        "明天会下雨吗",
        "附近有什么好吃的餐厅推荐",
        "鸡蛋怎么煮才能刚好十分钟",
        "从这里到机场打车要多久",
        "周末有什么适合全家去的地方",
        "感冒了应该吃什么药",
        "怎么判断牛油果熟没熟",
        "明天的足球比赛几点开始",
        "坐地铁去火车站要多少分钟",
        "夏天室内空调开多少度合适",
        "有什么简单又好看的家常菜做法",
        // ja (9)
        "今日の天気はどうですか",
        "明日は雨ですか",
        "この辺でおすすめのレストランはどこですか",
        "卵を茹でる適切な時間は何分ですか",
        "空港までは電車で行くとどのくらいですか",
        "週末に家族で行ける所はありますか",
        "風邪を引いたら何を食べるべきですか",
        "アボカドが熟しているか見分けるにはどうすればいいですか",
        "明日のサッカー試合は何時からですか",
        // en (9)
        "What is the weather like today",
        "Will it rain tomorrow",
        "Which restaurant nearby is open late",
        "How do I boil an egg for exactly ten minutes",
        "How long does it take to drive to the airport",
        "What should I take for a common cold",
        "How do I know if an avocado is ripe",
        "What time does the match start tomorrow",
        "Which movie is popular this week",
    ]

    /// First sentence of a chunk, used as an in-library sample question on
    /// the chat-unconfigured fallback path: split on 。/. ! ? newlines;
    /// first segment with ≥6 characters, else the first 40 characters.
    static func firstSentence(of chunk: String) -> String {
        for sep in ["。", ".", "！", "?", "\n", "？"] {
            if let r = chunk.range(of: sep) {
                let head = String(chunk[chunk.startIndex..<r.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                if head.count >= 6 { return head }
            }
        }
        return String(chunk.prefix(40))
    }
}