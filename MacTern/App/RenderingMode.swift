import Darwin
import Metal

enum RenderingMode: String {
    case automatic, software, metal, openGL

    var candidates: ArraySlice<GPUBackend> {
        switch self {
        case .automatic: Self.isAppleSilicon ? [.metal, .openGL] : [.openGL, .metal]
        case .software: []
        case .metal: [.metal]
        case .openGL: [.openGL]
        }
    }

    private static let isAppleSilicon: Bool = {
#if arch(arm64)
        true
#else
        var arm64: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &arm64, &size, nil, 0) == 0 && arm64 == 1
#endif
    }()
}

enum GPUBackend {
    case metal, openGL

    static let isMetalAvailable = MTLCreateSystemDefaultDevice() != nil
}
