import Foundation

@main
struct Bench {
    static func main() async throws {
        let db = try History(root: nil)
        let fragment = String(repeating: "剪贴板性能样本 Copy test demo. ", count: 10)
        print("bytes/sample body", fragment.utf8.count)
        let queries = [
            ("tabs", Request(op: "boards")), ("sources", Request(op: "sources")),
            ("list", Request(op: "list", query: Query(), offset: 0)),
            ("hit1", Request(op: "list", query: Query(text: "唯一匹配"), offset: 0)),
            ("miss", Request(op: "list", query: Query(text: "无结果搜索"), offset: 0)),
            ("hitAll", Request(op: "list", query: Query(text: "剪贴"), offset: 0)),
            ("page2ByID", Request(op: "cards", ids: Array(Int64(97)...Int64(192)))),
        ]
        for i in 1...50000 {
            let app = "app\(i % 24)"
            let val = "\(i)" + fragment + (i == 5 ? "唯一匹配" : "")
            try await db.call(
                Request(
                    op: "capture", source: Source(name: app, bundle: "sample." + app), front: "sample." + app,
                    time: Int64(i)), data: [["public.utf8-plain-text": Data(val.utf8)]])
            if i == 1000 || i == 10000 || i == 50000 {
                for (name, req) in queries {
                    var times = [Double]()
                    var total = 0
                    for step in 0...10 {
                        let now = DispatchTime.now().uptimeNanoseconds
                        let r = try await db.call(req)
                        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - now) / 1e6
                        total = r.count ?? r.cards?.count ?? r.sources?.count ?? r.boards?.count ?? -1
                        if step > 0 { times.append(elapsed) }
                    }
                    let m = times.sorted()
                    print("\(i) \(name): results=\(total) median_ms=\(String(format:"%.2f",(m[4]+m[5])/2))")
                }
            }
        }
    }
}
