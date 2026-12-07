import CoreML
import Foundation

/// 한 면의 각인 판독 결과 — 정본 `infer.py` `decide` 의 답.
public struct ImprintReading: Sendable, Equatable {
    /// **확신 글자.** 후보 좁히기(요청의 `imprint`, 출처 MODEL)에 쓰는 값.
    /// 보류·판독 실패는 nil 이다 — 빈 문자열은 "각인 없는 알약만" 조건이라 모델이 내면 안 된다.
    public let sure: String?
    /// 고른 후보의 확신하는 연속 두 글자와 그 확신도(`best_pair`).
    public let pair: String
    public let score: Double
    /// 고른 후보의 전체 판독문.
    public let text: String
}

/// 각인 판독기 — 정본 `models/imprint/20261105-crnn-tpsband-pseudob6-s4/infer.py` 를 그대로 옮겼다.
///
/// ```
/// 크롭 → 흑백 → 128 정사각 → 확대 6배율 × 회전 24방향 = 144뷰 → CLAHE → 띠 정류 CRNN(배치 24) → CTC 그리디
///      → best_pair 최대 후보 → 확신도 0.90 이상이면 확률 0.95 이상 글자 = 확신 글자
///      → 답이 없으면 한 글자 경로(같은 한 글자를 세 화면 이상이 확신)
/// ```
///
/// **연산 장치 두 레인에 나눠 돈다(ANE + CPU).** GPU 는 쓰지 않는다(`ImprintReaderModel` 참고).
/// 알약 하나 = 배치 6개(배율 하나가 24방향 = 배치 하나)이고, 여러 알약의 배치를 두 레인이 먼저 빈 쪽부터
/// 가져간다. 알약 단위로 나누면 알약이 1개일 때 레인 하나가 논다(iPhone 12 실측: 알약 1개 각인 −41%).
/// 레인마다 모델을 따로 연다 — `MLModel` 하나를 여러 스레드가 동시에 부르지 않는다.
public final class ImprintReader: @unchecked Sendable {

    public static let zooms: [Double] = [1.0, 1.2, 1.4, 1.7, 2.0, 2.4]
    public static let rotations = 24
    /// 확신 글자 임계 — 글자 확률(소수 셋째 자리 반올림) 이 이상.
    public static let sureThreshold = 0.95
    /// 채택 조건 — 고른 후보의 best_pair 확신도가 이 미만이면 확신 글자를 내지 않는다.
    public static let acceptThreshold = 0.90
    /// 한 글자 경로 — 같은 한 글자를 확신한 후보가 이만큼은 있어야 답한다.
    static let singleLetterMinViews = 3

    static let charset = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")

    private let lanes: [ImprintReaderModel]

    /// - Parameters:
    ///   - computeUnits: 레인마다 하나. 기본은 ANE(`.cpuAndNeuralEngine`) + CPU.
    ///   - modelURL: 컴파일된 `.mlmodelc`. nil 이면 번들에서 찾는다.
    public init(computeUnits: [MLComputeUnits] = [.cpuAndNeuralEngine, .cpuOnly], modelURL: URL? = nil) throws {
        precondition(!computeUnits.isEmpty)
        lanes = try computeUnits.map { try ImprintReaderModel(url: modelURL, computeUnits: $0) }
    }

    /// 여러 면을 한 번에 읽는다. 결과 순서는 입력 순서와 같다.
    public func read(_ faces: [GrayImage]) throws -> [ImprintReading] {
        guard !faces.isEmpty else { return [] }
        let resized = faces.map { PillFacePreprocess.squared($0, size: ImprintReaderModel.inputSize) }

        // 작업 = (면, 배율) = 24방향 = 배치 하나. 면 순서로 줄 세워 앞 알약부터 끝나게 한다.
        let jobs = resized.indices.flatMap { face in Self.zooms.indices.map { (face: face, zoom: $0) } }
        let queue = JobQueue(count: jobs.count)
        let results = ResultStore(count: jobs.count)

        DispatchQueue.concurrentPerform(iterations: lanes.count) { lane in
            let model = lanes[lane].model
            while let index = queue.next(), results.error == nil {
                let job = jobs[index]
                do {
                    let tensors = Self.views(of: resized[job.face], zoom: Self.zooms[job.zoom])
                    let candidates = try Self.infer(model, tensors: tensors, zoom: Self.zooms[job.zoom])
                    results.set(index, candidates)
                } catch {
                    results.fail(error)
                }
            }
        }
        if let error = results.error { throw error }

        return resized.indices.map { face in
            // 배율 순서 → 방향 순서로 이어 붙여야 정본과 같은 후보 순서가 된다(동점이면 앞 후보).
            let candidates = Self.zooms.indices.flatMap { results.value(face * Self.zooms.count + $0) }
            return Self.answer(from: candidates)
        }
    }

    // MARK: - 전처리 (read_image)

    /// 한 배율의 24방향 텐서 — `zoom_frame` → `warpAffine` → CLAHE → [-1, 1]. 방향끼리 독립이라 나눠 만든다.
    static func views(of face128: GrayImage, zoom: Double) -> [[Float]] {
        let size = ImprintReaderModel.inputSize
        let framed = PillFacePreprocess.zoomFrame(face128, zoom: zoom, size: size)
        var tensors = [[Float]](repeating: [], count: rotations)
        tensors.withUnsafeMutableBufferPointer { out in
            let out = out
            DispatchQueue.concurrentPerform(iterations: rotations) { i in
                let angle = Double(i) * 360.0 / Double(rotations)
                let view = PillFacePreprocess.clahe(PillFacePreprocess.rotated(framed, degrees: angle))
                // `to_tensor` — float32 로 /255 → −0.5 → /0.5 (순서까지 같게)
                out[i] = view.pixels.map { (Float($0) / 255 - 0.5) / 0.5 }
            }
        }
        return tensors
    }

    // MARK: - 추론 · 디코드

    struct Candidate {
        let chars: [(Character, Double)]   // 글자별 확률(반올림 전)
        let pair: String
        let score: Double                  // best_pair — 정렬·채택에 쓴다. 반올림하면 1등 후보가 바뀐다
        var text: String { String(chars.map(\.0)) }
    }

    /// 배치 하나(24뷰) → 뷰마다 CTC 그리디 디코드.
    private static func infer(_ model: MLModel, tensors: [[Float]], zoom: Double) throws -> [Candidate] {
        let batch = ImprintReaderModel.batchSize, side = ImprintReaderModel.inputSize
        precondition(tensors.count == batch)
        let input = try MLMultiArray(shape: [NSNumber(value: batch), 1, NSNumber(value: side), NSNumber(value: side)],
                                     dataType: .float32)
        let pointer = input.dataPointer.bindMemory(to: Float.self, capacity: input.count)
        for (b, tensor) in tensors.enumerated() {
            tensor.withUnsafeBufferPointer { pointer.advanced(by: b * side * side).update(from: $0.baseAddress!, count: side * side) }
        }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(multiArray: input)]))
        // 출력이 셋(logits · p180 · band)이라 이름으로 꺼낸다.
        guard let logits = output.featureValue(for: "logits")?.multiArrayValue else {
            throw ImprintReaderModelError.missingOutput
        }
        return (0..<batch).map { decode(logits, batchIndex: $0) }
    }

    /// `decode_conf` — 시간축마다 softmax 최대 클래스, 공백(0)·연속 중복을 건너뛴다. 확률은 그 클래스의 softmax.
    static func decode(_ logits: MLMultiArray, batchIndex b: Int) -> Candidate {
        // (T, B, C) — 시간축 먼저
        let steps = logits.shape[0].intValue, classes = logits.shape[2].intValue
        let st = logits.strides[0].intValue, sb = logits.strides[1].intValue, sc = logits.strides[2].intValue
        let p = logits.dataPointer.bindMemory(to: Float.self, capacity: logits.count)

        var chars: [(Character, Double)] = []
        var previous = 0
        for t in 0..<steps {
            let base = t * st + b * sb
            var best = 0
            var maxLogit = -Float.greatestFiniteMagnitude
            for c in 0..<classes where p[base + c * sc] > maxLogit { maxLogit = p[base + c * sc]; best = c }
            var sum = 0.0
            for c in 0..<classes { sum += exp(Double(p[base + c * sc]) - Double(maxLogit)) }
            if best != 0 && best != previous { chars.append((charset[best - 1], 1.0 / sum)) }
            previous = best
        }
        let (pair, score) = bestPair(chars)
        return Candidate(chars: chars, pair: pair, score: score)
    }

    /// `best_pair` — 인접 두 글자 확률 중 **낮은 쪽이 가장 높은** 창. 반올림 전 확률로 고른다.
    static func bestPair(_ chars: [(Character, Double)]) -> (String, Double) {
        var best = "", score = 0.0
        guard chars.count >= 2 else { return (best, score) }
        for i in 0..<(chars.count - 1) {
            let s = min(chars[i].1, chars[i + 1].1)
            if s > score { best = String([chars[i].0, chars[i + 1].0]); score = s }
        }
        return (best, score)
    }

    /// 확신 글자 — 정본은 글자 확률을 소수 셋째 자리로 반올림한 값으로 임계를 비교한다(0.9496 → 0.950 통과).
    static func sureText(_ candidate: Candidate) -> String {
        String(candidate.chars.filter { round($0.1, digits: 3) >= sureThreshold }.map(\.0))
    }

    /// `decide` — 확신도 최대 후보(동점이면 앞 후보)가 채택 조건을 넘으면 그 확신 글자, 아니면 한 글자 경로.
    static func answer(from candidates: [Candidate]) -> ImprintReading {
        guard var best = candidates.first else { return ImprintReading(sure: nil, pair: "", score: 0, text: "") }
        for candidate in candidates.dropFirst() where candidate.score > best.score { best = candidate }
        var sure: String?
        if best.score >= acceptThreshold {
            let text = sureText(best)
            sure = text.isEmpty ? nil : text
        }
        return ImprintReading(sure: sure ?? singleLetter(from: candidates), pair: best.pair, score: best.score, text: best.text)
    }

    /// 한 글자 경로 — best_pair 는 두 글자 쌍이라 한 글자 각인에는 답을 못 낸다. 확신 글자가 정확히 한 자인
    /// 후보들 중 가장 많이 나온 글자(동수면 먼저 나온 글자)가 세 후보 이상이면 그 글자를 낸다.
    private static func singleLetter(from candidates: [Candidate]) -> String? {
        var order: [String] = [], count: [String: Int] = [:], top: [String: Double] = [:]
        for candidate in candidates {
            let text = sureText(candidate)
            guard text.count == 1 else { continue }
            if count[text] == nil { order.append(text) }
            count[text, default: 0] += 1
            top[text] = max(top[text] ?? 0, candidate.chars.map(\.1).max() ?? 0)
        }
        guard var pick = order.first else { return nil }
        for text in order.dropFirst() where count[text, default: 0] > count[pick, default: 0] { pick = text }
        guard count[pick, default: 0] >= singleLetterMinViews, top[pick, default: 0] >= sureThreshold else { return nil }
        return pick
    }

    /// 파이썬 `round(x, n)` — 짝수 반올림.
    static func round(_ x: Double, digits: Int) -> Double {
        let scale = pow(10.0, Double(digits))
        return (x * scale).rounded(.toNearestOrEven) / scale
    }
}

// MARK: - 레인 공유 상태

/// 레인들이 나눠 갖는 작업 번호표.
private final class JobQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var nextIndex = 0
    private let count: Int
    init(count: Int) { self.count = count }

    func next() -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard nextIndex < count else { return nil }
        defer { nextIndex += 1 }
        return nextIndex
    }
}

/// 작업별 후보. 레인이 제자리에 쓰므로 순서는 작업 번호로 복원된다.
private final class ResultStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[ImprintReader.Candidate]]
    private var firstError: Error?
    init(count: Int) { values = Array(repeating: [], count: count) }

    var error: Error? { lock.lock(); defer { lock.unlock() }; return firstError }
    func value(_ i: Int) -> [ImprintReader.Candidate] { lock.lock(); defer { lock.unlock() }; return values[i] }
    func set(_ i: Int, _ candidates: [ImprintReader.Candidate]) { lock.lock(); values[i] = candidates; lock.unlock() }
    func fail(_ error: Error) { lock.lock(); if firstError == nil { firstError = error }; lock.unlock() }
}
