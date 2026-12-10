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
}
