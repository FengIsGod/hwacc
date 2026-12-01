import CoreMedia
import VideoToolbox

/// What this device reports about the codecs the transcoder needs.
enum Capabilities {
    static func report() -> [String] {
        let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        let (hevc, main10) = hevcEncoder()
        return [
            "AV1 HW decode: \(av1 ? "yes" : "NO — this device cannot transcode")",
            "HEVC HW encode 4K: \(hevc ? "yes" : "NO")",
            "HEVC Main10 encode: \(main10 ? "yes" : "no")",
        ]
    }

    private static func hevcEncoder() -> (Bool, Bool) {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 3840, height: 2160, codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard status == noErr, let session else { return (false, false) }
        defer { VTCompressionSessionInvalidate(session) }
        var hw = true // iPhones only ship hardware HEVC encoders; query when the API exists
        if #available(iOS 17.4, *) {
            var value: Unmanaged<CFBoolean>?
            let status = withUnsafeMutablePointer(to: &value) {
                VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                      allocator: nil, valueOut: UnsafeMutableRawPointer($0))
            }
            if status == noErr, let value { hw = CFBooleanGetValue(value.takeRetainedValue()) }
        }
        let main10 = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                          value: kVTProfileLevel_HEVC_Main10_AutoLevel) == noErr
        return (hw, main10)
    }
}
