import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct MediaProbeTests {
    private let sampleURL = URL(fileURLWithPath: "/tmp/MVI_0428.MP4")

    @Test
    func parsesHEVCHLGVFRAndAudio() throws {
        let json = """
        {
          "streams": [
            {
              "index": 0,
              "codec_name": "hevc",
              "codec_long_name": "H.265 / HEVC",
              "codec_type": "video",
              "profile": "Main 10",
              "width": 3840,
              "height": 2160,
              "pix_fmt": "yuv420p10le",
              "bits_per_raw_sample": "10",
              "has_b_frames": 2,
              "r_frame_rate": "60000/1001",
              "avg_frame_rate": "57000/1001",
              "time_base": "1/90000",
              "start_time": "0.000000",
              "duration": "120.500000",
              "color_space": "bt2020nc",
              "color_transfer": "arib-std-b67",
              "color_primaries": "bt2020"
            },
            {
              "index": 1,
              "codec_name": "aac",
              "codec_type": "audio",
              "sample_rate": "48000",
              "channels": 2,
              "channel_layout": "stereo",
              "time_base": "1/48000",
              "start_time": "0.000000",
              "duration": "120.500000"
            }
          ],
          "format": {
            "format_name": "mov,mp4,m4a,3gp,3g2,mj2",
            "format_long_name": "QuickTime / MOV",
            "start_time": "0.000000",
            "duration": "120.500000",
            "size": "52428800",
            "bit_rate": "3480000"
          }
        }
        """.data(using: .utf8)!

        let info = try MediaProbe.parse(jsonData: json, url: sampleURL)
        let video = try #require(info.primaryVideo)

        #expect(video.codecName == "hevc")
        #expect(video.displayCodecName == "HEVC")
        #expect(video.bitDepth == 10)
        #expect(video.hdrFormat == .hlg)
        #expect(video.isVFR)
        #expect(video.hasBFrames)
        #expect(video.width == 3840)
        #expect(video.height == 2160)
        #expect(info.audioStreams.count == 1)
        #expect(info.audioSummary == "Audio AAC")
        #expect(info.statusBarSummary.contains("10-bit"))
        #expect(info.statusBarSummary.contains("HLG"))
        #expect(info.statusBarSummary.contains("VFR"))
    }

    @Test
    func parsesDolbyVisionRotationAndAuxiliaryStreams() throws {
        let json = """
        {
          "streams": [
            {
              "index": 0,
              "codec_name": "hevc",
              "codec_type": "video",
              "width": 1920,
              "height": 1080,
              "pix_fmt": "yuv420p10le",
              "r_frame_rate": "30/1",
              "avg_frame_rate": "30/1",
              "time_base": "1/600",
              "color_transfer": "smpte2084",
              "side_data_list": [
                { "side_data_type": "DOVI configuration record" },
                { "side_data_type": "Display Matrix", "rotation": -90 }
              ]
            },
            {
              "index": 1,
              "codec_name": "none",
              "codec_type": "data",
              "codec_tag_string": "mebx"
            }
          ],
          "format": {
            "format_name": "mov,mp4,m4a,3gp,3g2,mj2",
            "duration": "15.0"
          }
        }
        """.data(using: .utf8)!

        let info = try MediaProbe.parse(jsonData: json, url: URL(fileURLWithPath: "/tmp/iphone.mov"))
        let video = try #require(info.primaryVideo)

        #expect(video.hdrFormat == .dolbyVision)
        #expect(video.rotationDegrees == -90)
        #expect(video.displayDimensions == "1080 × 1920")
        #expect(info.audioStreams.isEmpty)
        #expect(info.audioSummary == "No Audio")
        #expect(info.auxiliaryStreams.count == 1)
        #expect(info.auxiliaryStreams[0].codecTag == "mebx")
    }

    @Test
    func rejectsMalformedJSON() {
        let bad = Data("not json".utf8)
        #expect(throws: MediaProbeError.self) {
            _ = try MediaProbe.parse(jsonData: bad, url: sampleURL)
        }
    }

    @Test
    func parsesHDR10MasteringDisplayContentLightLevelAndHDR10Plus() throws {
        let json = """
        {
          "streams": [
            {
              "index": 0,
              "codec_name": "hevc",
              "codec_type": "video",
              "width": 3840,
              "height": 2160,
              "pix_fmt": "yuv420p10le",
              "bits_per_raw_sample": "10",
              "r_frame_rate": "60/1",
              "avg_frame_rate": "60/1",
              "time_base": "1/60000",
              "color_space": "bt2020nc",
              "color_transfer": "smpte2084",
              "color_primaries": "bt2020",
              "side_data_list": [
                {
                  "side_data_type": "Mastering display metadata",
                  "min_luminance": "50/10000",
                  "max_luminance": "40000000/10000"
                },
                {
                  "side_data_type": "Content light level metadata",
                  "max_content": 1500,
                  "max_average": 450
                },
                {
                  "side_data_type": "HDR10+ Dynamic Metadata (SMPTE 2094-40)"
                }
              ]
            }
          ],
          "format": {
            "format_name": "mov,mp4,m4a,3gp,3g2,mj2",
            "duration": "10.0"
          }
        }
        """.data(using: .utf8)!

        let info = try MediaProbe.parse(jsonData: json, url: sampleURL)
        let video = try #require(info.primaryVideo)
        let meta = try #require(video.hdrMetadata)

        #expect(video.hdrFormat == .hdr10)
        #expect(meta.maxContentLightLevel == 1500)
        #expect(meta.maxFrameAverageLightLevel == 450)
        #expect(meta.masteringDisplayMaxLuminance == 4000.0)
        #expect(meta.masteringDisplayMinLuminance == 0.005)
        #expect(meta.isHDR10Plus)
        #expect(meta.peakBrightnessNits == 1500)
        #expect(video.hdrDisplayLabel == "HDR10+")
        #expect(video.hdrStatusFullText == "HDR10+ · Peak 1500 nits · Avg 450 nits · BT.2020")
        #expect(video.hdrStatusCompactText == "HDR10+ · 1500 nits")
        #expect(!info.statusBarSummaryWithoutHDRBadge.contains("HDR10"))
        #expect(video.hdrTooltipLines.contains("Peak Brightness (MaxCLL): 1500 nits"))
        #expect(video.hdrTooltipLines.contains("Max Frame Average (MaxFALL): 450 nits"))
        #expect(video.hdrTooltipLines.contains("Mastering Display: 0.0050–4000 nits"))
    }

    @Test
    func filtersZeroHDRLuminanceValues() throws {
        let json = """
        {
          "streams": [
            {
              "index": 0,
              "codec_name": "hevc",
              "codec_type": "video",
              "width": 1920,
              "height": 1080,
              "pix_fmt": "yuv420p10le",
              "r_frame_rate": "24/1",
              "avg_frame_rate": "24/1",
              "time_base": "1/24000",
              "color_transfer": "smpte2084",
              "color_primaries": "bt2020",
              "side_data_list": [
                {
                  "side_data_type": "Content light level metadata",
                  "max_content": 0,
                  "max_average": 0
                }
              ]
            }
          ],
          "format": {
            "format_name": "mov,mp4,m4a,3gp,3g2,mj2",
            "duration": "5.0"
          }
        }
        """.data(using: .utf8)!

        let info = try MediaProbe.parse(jsonData: json, url: sampleURL)
        let video = try #require(info.primaryVideo)

        #expect(video.hdrMetadata == nil)
        #expect(video.hdrStatusFullText == "HDR10 · PQ · BT.2020")
        #expect(video.hdrStatusCompactText == "HDR10 · BT.2020")
        #expect(video.hdrStatusFullText?.contains("0 nits") == false)
    }

    @Test
    func parsesFirstFrameHDRSideDataJSON() throws {
        let frameJSON = """
        {
          "frames": [
            {
              "side_data_list": [
                {
                  "side_data_type": "Mastering display metadata",
                  "min_luminance": "1/10000",
                  "max_luminance": "10000000/10000"
                },
                {
                  "side_data_type": "Content light level metadata",
                  "max_content": 1000,
                  "max_average": 400
                }
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let parsed = MediaProbe.parseFirstFrameHDRSideData(jsonData: frameJSON)
        let meta = try #require(parsed.hdrMetadata)
        #expect(!parsed.hasDolbyVision)
        #expect(meta.maxContentLightLevel == 1000)
        #expect(meta.maxFrameAverageLightLevel == 400)
        #expect(meta.masteringDisplayMaxLuminance == 1000.0)
        #expect(meta.masteringDisplayMinLuminance == 0.0001)
    }

    @Test
    func probesRealHDR10FileLuminanceFromFrameSEI() async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else { return }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCut-hdr-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hdrURL = tempDir.appendingPathComponent("sample_hdr10.mp4")
        _ = try await ProcessRunner().run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y", "-v", "error",
            "-f", "lavfi", "-i", "color=c=white:s=160x90:r=24:d=0.25",
            "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
            "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
            "-x265-params", "hdr-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400",
            hdrURL.path
        ])

        let info = try await MediaProbe().probe(url: hdrURL)
        let video = try #require(info.primaryVideo)
        #expect(video.hdrFormat == .hdr10)
        #expect(video.hdrMetadata?.maxContentLightLevel == 1000)
        #expect(video.hdrMetadata?.maxFrameAverageLightLevel == 400)
        #expect(video.hdrMetadata?.masteringDisplayMaxLuminance == 1000.0)
        #expect(video.hdrStatusFullText?.contains("Peak 1000 nits") == true)
        #expect(video.hdrStatusFullText?.contains("Avg 400 nits") == true)
    }
}
