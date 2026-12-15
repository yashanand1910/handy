"""Enable additional simulator-only screens in CI's disposable checkout."""
from pathlib import Path
from shutil import copyfile

copyfile('store/capture/ActivityShots.swift', 'HandyUITests/ActivityShots.swift')
p = Path('Handy/HandyApp.swift')
s = p.read_text()
anchor = '                case "activity":'
assert s.count(anchor) == 1
p.write_text('import ActivityKit\n' + s.replace(anchor, '''                case "usage":
                    UsageView()
                case "livecard":
                    AgentsView().task {
                        try? await Task.sleep(for: .seconds(1))
                        do {
                            let attributes = AgentsAttributes(host: Demo.host.name)
                            _ = try Activity.request(attributes: attributes,
                                content: .init(state: Demo.activity, staleDate: nil), pushType: nil)
                        } catch { print("Live Activity error: \\(error)") }
                    }
''' + anchor))
