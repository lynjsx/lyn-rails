# Ruby Functions in the Browser (`__pe.rb`)

When interactive `.lynr` components call idiomatic Ruby methods on strings, arrays, hashes, or numbers inside reactive expressions or event handlers, Lyn Rails compiles them to tree-shaken helpers from `runtime/dist/rb.json` (`__pe.rb.*`).

**Only the exact helpers called on a page are shipped**—plus their transitive internal dependencies.

## Supported Ruby Methods in Reactive Expressions

| Category | Supported Ruby Methods & Idioms |
| --- | --- |
| **Strings** | `.upcase`, `.downcase`, `.capitalize`, `.strip`, `.lstrip`, `.rstrip`, `.length`, `.size`, `.empty?`, `.include?`, `.start_with?`, `.end_with?`, `.split`, `.gsub`, `.sub`, `.slice`, `.to_s`, `.to_i`, `.to_f`, `"#{interp}"` |
| **Arrays** | `.map`, `.select`, `.reject`, `.filter`, `.find`, `.any?`, `.all?`, `.none?`, `.length`, `.size`, `.count`, `.empty?`, `.first`, `.last`, `.include?`, `.join`, `.reverse`, `.sort`, `.sort_by`, `.uniq`, `.compact`, `.flatten`, `.sum`, `.min`, `.max`, `.push`, `.concat` |
| **Hashes** | `h["key"]`, `.keys`, `.values`, `.key?`, `.has_key?`, `.merge`, `.empty?`, `.length`, `.size` |
| **Truthiness & Nil** | Ruby truthiness (`false` and `nil` are falsy; `0` and `""` are truthy!), `.nil?`, `.present?`, `.blank?`, `||`, `&&`, ternary `a ? b : c` |
| **Z-Index** | `z_index(:modal, 0)`, `z_index_next(:modal)`, `z_index_release(:modal, z)` |

## Inspecting Your Exact Tree-Shaken Footprint

Use `lynr compile` or **Lyn Studio → Diagnostics** to inspect the exact byte count and helper list emitted for any `.lynr` file:

```bash
lynr compile examples/taskboard/ui/pages/index.lynr
# === JS (modules: blocks, server, live, call, nav; rb: truthy, upcase, select, map, count) ===
```

## Server-Only Code Stays Strictly on the Server

Any method referencing ActiveRecord, `Lyn::Db`, `File`, `Net::HTTP`, `ENV`, `Lyn::Mail`, `Lyn::Storage`, or `Lyn::Queue` is **never** bundled for the browser. Calling it inside an event handler automatically generates a typed `POST /_lyn/rpc` call instead.
