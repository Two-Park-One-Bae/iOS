import CoreML
import Foundation

public enum ImprintReaderModelError: LocalizedError {
    case missingModel
    case missingOutput

    public var errorDescription: String? {
        switch self {
        case .missingModel: return "앱 번들에서 \(ImprintReaderModel.resourceName).mlmodelc를 찾지 못했습니다."
        case .missingOutput: return "각인 모델 출력(logits)을 읽지 못했습니다."
        }
    }
}

/// 각인 판독기(띠 정류 CRNN + 띠 방향 분류기, 시드 4) CoreML 모델 (NM-459 · NM-656).
///
/// 입력 `image` [24,1,128,128] — CLAHE 를 끝낸 흑백. 출력 `logits` [64,24,37] (시간축 · 배치 · 클래스).
/// 글자 줄 펴기 → 180° 뒤집힘 판단 → 판독이 모델 하나에 들어 있다. `p180` · `band` 출력은 원인 추적용이라 앱은 안 쓴다.
/// 배치 24 고정: 가변 shape 은 ANE 를 잘 못 탄다. (배율·방향) 조합을 묶어 한 번에 넘긴다.
///
/// **혼합 정밀도(keepgeo)** — matmul 과 띠 좌표 계산 · grid_sample · 띠 8비트 절삭만 fp32, 나머지는 fp16 이라 ANE 를 탄다.
/// matmul 만 남긴 keepmatmul 은 쓰면 안 된다: ANE 에서 뒤집힘 판단이 화면 62% 에서 바뀐다(고정 텐서 32면, CPU 는 정상).
/// **BiLSTM 은 시점마다 푼 1×1 합성곱이다(unroll).** CoreML `lstm` 연산은 ANE 를 못 타 CPU 로 가는데, 시간축이 64 라
/// 그대로 두면 iPhone 12 에서 예전 모델보다 약 1.5배 느리다. 풀면 비슷한 속도가 된다(가중치·식은 같다).
/// 규격·전처리는 ML 레포 `models/imprint/20261105-crnn-tpsband-pseudob6-s4/INFO.md`.
public final class ImprintReaderModel {
    static let resourceName = "ImprintBand_s4_b24_keepgeo_unroll"
    public static let batchSize = 24
    public static let inputSize = 128

    public let model: MLModel

    /// `.cpuAndNeuralEngine` 이면 fp16 연산은 ANE, fp32 연산은 CPU 로 돈다. **GPU 는 쓰지 않는다** —
    /// GPU(MPSGraph) 첫 그래프 특수화에서 앱이 죽는 크래시를 피한다(2.0.1, iOS 27 · A19).
    /// `ImprintReader` 가 레인마다 하나씩 연다.
    /// - Parameter url: 컴파일된 `.mlmodelc`. nil 이면 이 프레임워크 번들에서 찾는다(대조 도구가 경로를 준다).
    public init(url: URL? = nil, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        guard let url = url ?? Bundle(for: ImprintReaderModel.self).url(forResource: Self.resourceName, withExtension: "mlmodelc") else {
            throw ImprintReaderModelError.missingModel
        }
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: config)
    }
}
