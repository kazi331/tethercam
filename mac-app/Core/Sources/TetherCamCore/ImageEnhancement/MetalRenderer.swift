// SPDX-License-Identifier: MIT
// MetalRenderer.swift
// TetherCam for macOS: NV12 -> NV12 on the GPU. Input planes are wrapped as
// textures over the decoder's IOSurface (no copy, no format conversion); output
// comes from a small reusable pool. The input is never written: VideoToolbox may
// still use it as a reference frame.
//
// Not thread-safe: EnhancementEngine allows one frame in flight at a time.

import CoreVideo
import Foundation
import Metal
import TetherCamContract

public enum EnhancementError: Error, CustomStringConvertible {
    case noMetalDevice
    case setup(String)

    public var description: String {
        switch self {
        case .noMetalDevice: return "No Metal GPU is available"
        case .setup(let what): return "Metal setup failed: \(what)"
        }
    }
}

final class MetalRenderer {

    enum Submission {
        case submitted
        /// The consumer still holds every output buffer: drop, like the scaler.
        case poolExhausted
        /// Could not process: publish the original frame.
        case failed
    }

    // Layout must match `Uniforms` in EnhancementShaders.
    private struct Uniforms {
        var exposureGain, redGain, greenGain, blueGain: Float
        var shadows, highlights, contrast, saturation, sharpness: Float
        var noiseReduction: UInt32
        var is601: UInt32
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let enhance: MTLComputePipelineState
    private let upscale: MTLComputePipelineState
    private let cache: CVMetalTextureCache

    private var pool: CVPixelBufferPool?
    private var poolSize = (width: 0, height: 0)
    private var scratch: (y: MTLTexture, c: MTLTexture)?
    private let poolAux = [
        kCVPixelBufferPoolAllocationThresholdKey: TetherCamContract.sinkQueueDepth + 2,
    ] as CFDictionary

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw EnhancementError.noMetalDevice }
        guard let queue = device.makeCommandQueue() else { throw EnhancementError.setup("command queue") }
        let library = try device.makeLibrary(source: EnhancementShaders.source, options: nil)
        guard let a = library.makeFunction(name: "enhanceNV12"),
              let b = library.makeFunction(name: "upscalePlane") else {
            throw EnhancementError.setup("shader functions")
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { throw EnhancementError.setup("texture cache") }
        self.device = device
        self.queue = queue
        self.enhance = try device.makeComputePipelineState(function: a)
        self.upscale = try device.makeComputePipelineState(function: b)
        self.cache = cache
    }

    func discardPool() {
        pool = nil
    }

    /// Encodes and commits without waiting. `completion` runs on a Metal thread
    /// with the finished buffer, or nil if the GPU reported an error; it is only
    /// called when the result is `.submitted`.
    func submit(_ input: CVPixelBuffer, adjustments a: ImageAdjustments,
                processing: (width: Int, height: Int),
                completion: @escaping (CVPixelBuffer?) -> Void) -> Submission {
        let width = CVPixelBufferGetWidth(input)
        let height = CVPixelBufferGetHeight(input)
        guard CVPixelBufferGetPixelFormatType(input) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              width % 2 == 0, height % 2 == 0, preparePool(width, height), let pool else { return .failed }

        var made: CVPixelBuffer?
        let rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, poolAux, &made)
        if rc == kCVReturnWouldExceedAllocationThreshold { return .poolExhausted }
        guard rc == kCVReturnSuccess, let output = made else { return .failed }

        guard let inY = wrap(input, plane: 0, .r8Unorm, write: false),
              let inC = wrap(input, plane: 1, .rg8Unorm, write: false),
              let outY = wrap(output, plane: 0, .r8Unorm, write: true),
              let outC = wrap(output, plane: 1, .rg8Unorm, write: true),
              let tInY = CVMetalTextureGetTexture(inY), let tInC = CVMetalTextureGetTexture(inC),
              let tOutY = CVMetalTextureGetTexture(outY), let tOutC = CVMetalTextureGetTexture(outC)
        else { return .failed }

        let scaled = processing.width != width || processing.height != height
        var target = (y: tOutY, c: tOutC)
        if scaled {
            guard let s = scratchTextures(processing.width, processing.height) else { return .failed }
            target = s
        }

        guard let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { return .failed }

        var uniforms = Self.uniforms(for: a, input: input)
        encoder.setComputePipelineState(enhance)
        encoder.setTextures([tInY, tInC, target.y, target.c], range: 0..<4)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        dispatch(encoder, enhance, target.c.width, target.c.height)

        if scaled {
            encoder.setComputePipelineState(upscale)
            for (source, destination) in [(target.y, tOutY), (target.c, tOutC)] {
                encoder.setTextures([source, destination], range: 0..<2)
                dispatch(encoder, upscale, destination.width, destination.height)
            }
        }
        encoder.endEncoding()

        // Keeps color tags (matrix, primaries, transfer function) intact.
        CVBufferPropagateAttachments(input, output)

        commands.addCompletedHandler { buffer in
            // The CVMetalTexture wrappers and the input must outlive the GPU work.
            withExtendedLifetime((inY, inC, outY, outC, input)) {
                completion(buffer.status == .completed ? output : nil)
            }
        }
        commands.commit()
        return .submitted
    }

    private static func uniforms(for a: ImageAdjustments, input: CVPixelBuffer) -> Uniforms {
        let matrix = CVBufferCopyAttachment(input, kCVImageBufferYCbCrMatrixKey, nil) as? String
        return Uniforms(
            exposureGain: Float(pow(2.0, a.exposure / 2.2)),   // EV applied to gamma-encoded RGB
            redGain: Float(1 + 0.15 * a.temperature),
            greenGain: Float(1 - 0.10 * a.tint),
            blueGain: Float(1 - 0.15 * a.temperature),
            shadows: Float(a.shadows),
            highlights: Float(a.highlights),
            contrast: Float(a.contrast),
            saturation: Float(a.saturation),
            sharpness: Float(a.sharpness),
            noiseReduction: UInt32(a.noiseReduction.rawValue),
            is601: matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) ? 1 : 0)
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ state: MTLComputePipelineState,
                          _ width: Int, _ height: Int) {
        let w = state.threadExecutionWidth
        let h = max(1, state.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    private func wrap(_ buffer: CVPixelBuffer, plane: Int, _ format: MTLPixelFormat,
                      write: Bool) -> CVMetalTexture? {
        let usage: MTLTextureUsage = write ? [.shaderRead, .shaderWrite] : [.shaderRead]
        let attributes = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
        var texture: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, buffer, attributes, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane),
            plane, &texture)
        return rc == kCVReturnSuccess ? texture : nil
    }

    private func preparePool(_ width: Int, _ height: Int) -> Bool {
        if pool != nil, poolSize == (width, height) { return true }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var made: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &made)
        pool = made
        poolSize = (width, height)
        return made != nil
    }

    private func scratchTextures(_ width: Int, _ height: Int) -> (y: MTLTexture, c: MTLTexture)? {
        if let s = scratch, s.y.width == width, s.y.height == height { return s }
        func make(_ format: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h,
                                                             mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        guard let y = make(.r8Unorm, width, height), let c = make(.rg8Unorm, width / 2, height / 2) else {
            return nil
        }
        scratch = (y, c)
        return scratch
    }
}
