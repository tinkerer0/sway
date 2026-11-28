//
//  SolverDiskCacheTests.swift
//  YouTubeKit
//
//  Sway: 전처리 결과를 디스크에 남겨 앱을 다시 켠 뒤에도 쓰는지 확인한다.
//

#if canImport(JavaScriptCore)
import Testing
import Foundation
@testable import YouTubeKit

@Suite(.serialized)
struct SolverDiskCacheTests {

    let playerURL = URL(string: "https://www.youtube.com/s/player/631d3938/tv-player-ias.vflset/tv-player-ias.js")!
    let request = SignatureSolver.SolveRequest(nInputs: ["KBx1qz7jMhxELa8c"], sigInputs: [])
    let expected = "ttPvh7WIptsgSw"

    @Test("앱을 다시 켠 것처럼 메모리 캐시를 비워도 디스크의 전처리 결과를 쓰고, 망가진 파일은 다시 만든다")
    func reusesAndRepairsDiskCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("solver-disk-\(UUID().uuidString)", isDirectory: true)
        let previous = SignatureSolver.diskDirectory
        SignatureSolver.diskDirectory = directory
        SignatureSolver.removeMemoryCache()
        defer { SignatureSolver.diskDirectory = previous; SignatureSolver.removeMemoryCache(); try? FileManager.default.removeItem(at: directory) }

        let (data, _) = try await URLSession.shared.data(from: playerURL)
        let js = try #require(String(data: data, encoding: .utf8))
        let file = directory.appendingPathComponent(SignatureSolver.diskKey(js) + ".js")

        let first = try SignatureSolver(js: js).batchSolve(request: request)
        #expect(SignatureSolver.lastSource == .full)
        #expect(first.nMap[request.nInputs[0]] == expected)
        #expect(FileManager.default.fileExists(atPath: file.path))

        let warm = try SignatureSolver(js: js).batchSolve(request: request)
        #expect(SignatureSolver.lastSource == .memory)
        #expect(warm.nMap == first.nMap)

        SignatureSolver.removeMemoryCache()
        let relaunched = try SignatureSolver(js: js).batchSolve(request: request)
        #expect(SignatureSolver.lastSource == .disk)
        #expect(relaunched.nMap == first.nMap)

        try Data("not a program".utf8).write(to: file)
        SignatureSolver.removeMemoryCache()
        let repaired = try SignatureSolver(js: js).batchSolve(request: request)
        #expect(SignatureSolver.lastSource == .full)
        #expect(repaired.nMap == first.nMap)
        #expect(try String(contentsOf: file, encoding: .utf8) != "not a program")
    }

    @Test("player 버전이 여러 개 쌓이면 최근 네 개만 남긴다")
    func keepsFourNewestPlayers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("solver-disk-\(UUID().uuidString)", isDirectory: true)
        let previous = SignatureSolver.diskDirectory
        SignatureSolver.diskDirectory = directory
        defer { SignatureSolver.diskDirectory = previous; try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (index, name) in ["oldest", "old", "middle", "recent"].enumerated() {
            let url = directory.appendingPathComponent("\(name).js")
            try Data(name.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index - 10) * 60)], ofItemAtPath: url.path)
        }
        SignatureSolver.writeDisk("newest", "program")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(names == ["middle.js", "newest.js", "old.js", "recent.js"])
    }
    // 실제 YouTube로 확인한다. 고정 파일·전처리 폴더는 임시 위치로 바꾸고 끝나면 되돌린다.
    func withIsolatedCaches(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("player-pin-\(UUID().uuidString)", isDirectory: true)
        let previousDisk = SignatureSolver.diskDirectory, previousPin = YouTube.playerPin.fileURL
        SignatureSolver.diskDirectory = root.appendingPathComponent("players", isDirectory: true)
        YouTube.playerPin.fileURL = root.appendingPathComponent("player-pin.json")
        YouTube.invalidateSharedPageContext()
        SignatureSolver.removeMemoryCache()
        defer {
            YouTube.invalidateSharedPageContext()
            SignatureSolver.diskDirectory = previousDisk; YouTube.playerPin.fileURL = previousPin
            SignatureSolver.removeMemoryCache(); try? FileManager.default.removeItem(at: root)
        }
        try await body(root)
    }

    @Test("앱을 다시 켠 것처럼 메모리를 비워도 고정한 player의 디스크 전처리본을 써서 전체 분석을 하지 않는다")
    func relaunchUsesPinnedPlayer() async throws {
        try await withIsolatedCaches { _ in
            let first = try await YouTube(videoID: "9bZkp7q19f0", methods: [.local]).streams
            #expect(!first.filterAudioOnly().isEmpty)
            let pinned = try #require(YouTube.playerPin.current())

            // 다시 켠 앱: 메모리의 공유 문맥·전처리본은 없고 디스크의 고정 파일·전처리본만 남는다.
            YouTube.invalidateSharedPageContext()
            YouTube.playerPin.pinIfAbsent(pinned)
            SignatureSolver.removeMemoryCache()
            let fullBefore = SignatureSolver.fullSolves
            let streams = try await YouTube(videoID: "ZFoNBxpXen4", methods: [.local]).streams
            #expect(SignatureSolver.fullSolves == fullBefore)
            #expect(YouTube.playerPin.current() == pinned)

            // 고정 player로 만든 재생 주소가 실제로 받아지는지 앞 2바이트만 받아 본다.
            let audio = try #require(streams.filterAudioOnly().highestAudioBitrateStream())
            try await audio.waitUntilAvailable()
            var request = URLRequest(url: audio.url)
            request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect([200, 206].contains((response as? HTTPURLResponse)?.statusCode ?? 0))
        }
    }

    @Test("고정한 player를 받을 수 없으면 고정을 버리고 페이지가 준 player로 재생 주소를 만든다")
    func brokenPinFallsBackToPagePlayer() async throws {
        try await withIsolatedCaches { _ in
            let broken = URL(string: "https://www.youtube.com/s/player/00000000/player_ias.vflset/en_US/base.js")!
            YouTube.playerPin.pinIfAbsent(broken)
            #expect(YouTube.playerPin.current() == broken)
            let streams = try await YouTube(videoID: "9bZkp7q19f0", methods: [.local]).streams
            #expect(!streams.filterAudioOnly().isEmpty)
            let repinned = try #require(YouTube.playerPin.current())
            #expect(repinned != broken)
        }
    }
    @Test("2026-11월 player(b485e332·92eef845 main/tcl)의 n·sig 서명을 해석한다", arguments: [
        ("https://www.youtube.com/s/player/b485e332/player_ias.vflset/en_US/base.js",
         "rYKKd90cGmViBQaX", "3zbfWwYE4asG8",
         "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F404142434445464748494A4B4C4D4E4F505152535455565758595A5B5C5D5E5F606162636465666768696A",
         "01020304050607081D0A0B0C0D0E0F101112131415161718191A1B1C3A1E1F202122232425262700292A2B2C2D2E2F30313233343536373839283B3C3D3E3F404142434445464748494A4B4C4D4E4F505152535455565758595A5B5C5D5E5F606162636465666768696A"),
        ("https://www.youtube.com/s/player/b485e332/player_ias_tcl.vflset/en_US/base.js",
         "rYKKd90cGmViBQaX", "vSwisZogGk3ro4",
         "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F404142434445464748494A4B4C4D4E4F505152535455565758595A5B5C5D5E5F606162636465666768696A",
         "230E0405060703090A0B0C0D020F101112131415161718191A1B1C1D1E1F202122082425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F404142434445464748494A4B4C4D4E4F505152535455565758595A5B5C5D5E5F6061626364656667"),
        ("https://www.youtube.com/s/player/92eef845/player_ias.vflset/en_US/base.js",
         "rYKKd90cGmViBQaX", "3tU2ya-IJqhNt",
         "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F404142434445464748494A4B4C4D4E4F505152535455565758595A5B5C5D5E5F606162636465666768696A",
         "5D6564636261605F5E445C5B5A595857565554535251504F4E4D4C4B4A494847464566434241403F3E3D3C3B3A393837363500333231302F692D2C2B2A292827262524232221201F1E1D1C1B1A191817161514131211100F0E0D0C0B0A09080706050403020134"),
        ("https://www.youtube.com/s/player/92eef845/player_ias_tcl.vflset/en_US/base.js",
         "rYKKd90cGmViBQaX", "Tk5OqnIAYVzPJeT",
         "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F404142434445464748494A4B4C4D4E4F505152535455565758595A5B5C5D5E5F606162636465666768696A",
         "696867666564636261605F5E5D5C5B5A5958576A5554535251504F4E4D4C4B4A494847464544433C41403F3E3D563B3A393837363534333231302F2E2D2C2B2A292827262524232221201F1E1D1C1B1A191817161514131211100F0E0D0C0B0A09080706050403"),
    ])
    func solvesNovember2026Players(_ urlString: String, _ nIn: String, _ nOut: String, _ sigInHex: String, _ sigOutHex: String) async throws {
        func hexBytes(_ hex: String) -> String {
            var bytes: [UInt8] = []
            var i = hex.startIndex
            while i < hex.endIndex {
                let next = hex.index(i, offsetBy: 2)
                bytes.append(UInt8(hex[i..<next], radix: 16)!)
                i = next
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        try await withIsolatedCaches { _ in
            let (data, _) = try await URLSession.shared.data(from: URL(string: urlString)!)
            let js = try #require(String(data: data, encoding: .utf8))
            let sigIn = hexBytes(sigInHex), sigOut = hexBytes(sigOutHex)
            let solved = try SignatureSolver(js: js).batchSolve(request: .init(nInputs: [nIn], sigInputs: [sigIn]))
            #expect(solved.nMap[nIn] == nOut)
            #expect(solved.sigMap[sigIn] == sigOut)
        }
    }
}

#endif
