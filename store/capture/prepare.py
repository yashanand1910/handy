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

# Use text-only sample messages. The screenshot environment has no uploaded photos
# or authenticated link previews. A single-plan setup also fits the narrow sidebar.
p = Path('Handy/Demo.swift')
s = p.read_text()
a = s.index('        // Stacks in the rail')
b = s.index('        return a', a)
s = s[:a] + s[b:]
a = s.index(r'\n\n/home/ubuntu/', s.index('static let messages:'))
b = s.index('"),', a)
s = s[:a] + s[b:]
s = s.replace('`beam`', '`web`').replace('Same fix in beam', 'Same fix in web')
s = s.replace('Live Activity redesign', 'Live Activities').replace('Fix flaky reconnect test', 'Fix reconnect test')
s = s.replace('The **reconnect** test flakes about 1 in 5 runs. Can you find out why?', 'Why does the **reconnect** test fail intermittently?')
s = s.replace('Nice. While you\'re there:', 'Thanks. One more thing:')
p.write_text(s)
p = Path('Handy/Store.swift')
s = p.read_text().replace('        usage = ["us-east-1": Demo.usage]', '''        var sample = Demo.usage
        if screen == "split" { sample.plans = nil }
        usage = ["us-east-1": sample]''')
p.write_text(s)

# Model screens: the public catalog snapshot (store/capture/catalog.json) as sample data
p = Path('Handy/HandyApp.swift')
s = p.read_text()
anchor = '                case "activity":'
assert s.count(anchor) == 1
p.write_text(s.replace(anchor, '''                case "models":
                    ModelsView()
                case "compare":
                    ModelsView(focus: .compare(Array((store.catalog?.models ?? []).prefix(3).map(\\.id))))
''' + anchor))
import shutil
shutil.copyfile('store/capture/catalog.json', 'Handy/SampleCatalog.json')
p = Path('Handy/Store.swift')
s = p.read_text()
a = '            catalog = Demo.catalog'
assert s.count(a) == 1
s = s.replace(a, a + '''
        case "models", "compare":
            catalog = Bundle.main.url(forResource: "SampleCatalog", withExtension: "json")
                .flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Catalog.self, from: $0) }''')
p.write_text(s)
