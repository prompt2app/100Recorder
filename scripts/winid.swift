import CoreGraphics
let pid = Int32(CommandLine.arguments[1])!
let ws = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as! [[String: Any]]
let w = ws.filter { ($0["kCGWindowOwnerPID"] as? Int32) == pid }
  .max { (($0["kCGWindowBounds"] as! [String: Double])["Width"]!) < (($1["kCGWindowBounds"] as! [String: Double])["Width"]!) }
print(w?["kCGWindowNumber"] ?? 0)
