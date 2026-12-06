import Foundation

// MARK: - 数学公式：常见 LaTeX 转成 Unicode 文本（不引入 KaTeX / WebView，轻量、可选中、随系统字号）
//
// 覆盖助手回答里最常见的写法：希腊字母、运算符和关系符、上下标（能转成 Unicode 上下标的转，转不了的保留 ^(…)）、
// \frac、\sqrt、\text / \mathbf / \mathrm、\left \right、矩阵和 cases 的简单排版。转不了的命令去掉反斜杠原样显示。

extension Agents {
    enum TeX {
        static func render(_ src: String) -> String {
            var p = Parser(Array(src))
            var s = p.parse(until: nil)
            s = s.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private struct Parser {
            let c: [Character]
            var i = 0
            init(_ c: [Character]) { self.c = c }

            mutating func parse(until end: Character?) -> String {
                var out = ""
                while i < c.count {
                    let ch = c[i]
                    if let end, ch == end { i += 1; return out }
                    switch ch {
                    case "\\": out += command()
                    case "{": i += 1; out += parse(until: "}")
                    case "^": i += 1; out += script(sup: true)
                    case "_": i += 1; out += script(sup: false)
                    case "&": i += 1; out += "  "
                    case "~": i += 1; out += " "
                    default: i += 1; out.append(ch)
                    }
                }
                return out
            }

            /// 下一个参数：{…} 或单个字符 / 命令
            mutating func arg() -> String {
                while i < c.count, c[i] == " " { i += 1 }
                guard i < c.count else { return "" }
                if c[i] == "{" { i += 1; return parse(until: "}") }
                if c[i] == "\\" { return command() }
                let x = c[i]; i += 1
                return String(x)
            }

            /// [可选参数]
            mutating func optArg() -> String? {
                guard i < c.count, c[i] == "[" else { return nil }
                i += 1
                var s = ""
                while i < c.count, c[i] != "]" { s.append(c[i]); i += 1 }
                i += 1
                return s
            }

            mutating func script(sup: Bool) -> String {
                let a = arg()
                let map = sup ? TeX.sup : TeX.sub
                let conv = a.map { map[$0] }
                if !a.isEmpty, conv.allSatisfy({ $0 != nil }) { return String(conv.compactMap { $0 }) }
                return (sup ? "^" : "_") + (a.count == 1 ? a : "(" + a + ")")
            }

            mutating func command() -> String {
                i += 1  // 跳过反斜杠
                guard i < c.count else { return "" }
                let first = c[i]
                if !first.isLetter {
                    i += 1
                    switch first {
                    case ",", ":", ";", " ": return " "
                    case "!": return ""
                    case "\\": return "\n"
                    case "{", "}", "$", "%", "&", "#", "_": return String(first)
                    case "|": return "‖"
                    default: return String(first)
                    }
                }
                var name = ""
                while i < c.count, c[i].isLetter { name.append(c[i]); i += 1 }
                switch name {
                case "frac", "dfrac", "tfrac":
                    let a = arg(), b = arg()
                    return wrap(a) + "⁄" + wrap(b)
                case "sqrt":
                    let n = optArg()
                    let a = arg()
                    let root = n == "3" ? "∛" : n == "4" ? "∜" : String((n ?? "").compactMap { TeX.sup[$0] }) + "√"
                    return root + (a.count == 1 ? a : "(" + a + ")")
                case "text", "textrm", "mathrm", "mathit", "mathbf", "boldsymbol", "operatorname", "textbf", "textit", "mathsf", "mathtt", "emph", "bm":
                    return arg()
                case "mathbb":
                    return String(arg().map { TeX.bb[$0] ?? $0 })
                case "mathcal", "mathscr":
                    return arg()
                case "hat": return arg() + "\u{0302}"
                case "bar", "overline": return arg() + "\u{0305}"
                case "vec": return arg() + "\u{20D7}"
                case "dot": return arg() + "\u{0307}"
                case "ddot": return arg() + "\u{0308}"
                case "tilde", "widetilde": return arg() + "\u{0303}"
                case "left", "right", "bigl", "bigr", "Bigl", "Bigr", "big", "Big", "bigg", "Bigg":
                    // 定界符：\left( → (，\left. → 空
                    guard i < c.count else { return "" }
                    if c[i] == "\\" { return command() }
                    let d = c[i]; i += 1
                    return d == "." ? "" : String(d)
                case "begin":
                    let env = arg()
                    if env == "cases" { return "{ " }
                    if env.hasSuffix("matrix") { return env == "pmatrix" ? "( " : env == "bmatrix" ? "[ " : env == "vmatrix" ? "| " : "" }
                    _ = optArg()
                    return ""
                case "end":
                    let env = arg()
                    if env.hasSuffix("matrix") { return env == "pmatrix" ? " )" : env == "bmatrix" ? " ]" : env == "vmatrix" ? " |" : "" }
                    return ""
                case "quad": return "  "
                case "qquad": return "    "
                case "displaystyle", "textstyle", "limits", "nolimits", "mathstrut", "label", "tag":
                    if name == "label" || name == "tag" { _ = arg() }
                    return ""
                default:
                    if let s = TeX.symbols[name] { return s }
                    return name
                }
            }

            private func wrap(_ s: String) -> String {
                s.count <= 1 || s.allSatisfy({ $0.isNumber || $0.isLetter }) ? s : "(" + s + ")"
            }
        }

        static let symbols: [String: String] = [
            // 希腊字母
            "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
            "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π",
            "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ", "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ", "phi": "ϕ",
            "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
            "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ",
            "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
            // 运算符
            "times": "×", "cdot": "·", "div": "÷", "pm": "±", "mp": "∓", "ast": "∗", "star": "⋆", "circ": "∘", "bullet": "•",
            "oplus": "⊕", "otimes": "⊗", "odot": "⊙", "cup": "∪", "cap": "∩", "setminus": "∖", "wedge": "∧", "land": "∧",
            "vee": "∨", "lor": "∨", "neg": "¬", "lnot": "¬",
            "sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∬", "iiint": "∭", "oint": "∮", "bigcup": "⋃", "bigcap": "⋂",
            "partial": "∂", "nabla": "∇", "infty": "∞", "prime": "′", "emptyset": "∅", "varnothing": "∅", "forall": "∀", "exists": "∃",
            "nexists": "∄", "ell": "ℓ", "hbar": "ℏ", "Re": "ℜ", "Im": "ℑ", "aleph": "ℵ", "angle": "∠", "triangle": "△", "degree": "°",
            "ldots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱", "dots": "…",
            // 关系
            "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥", "neq": "≠", "ne": "≠", "approx": "≈", "sim": "∼", "simeq": "≃",
            "cong": "≅", "equiv": "≡", "propto": "∝", "ll": "≪", "gg": "≫", "in": "∈", "notin": "∉", "ni": "∋",
            "subset": "⊂", "supset": "⊃", "subseteq": "⊆", "supseteq": "⊇", "perp": "⊥", "parallel": "∥", "mid": "∣",
            "models": "⊨", "vdash": "⊢", "coloneqq": "≔",
            // 箭头
            "to": "→", "rightarrow": "→", "leftarrow": "←", "gets": "←", "leftrightarrow": "↔", "Rightarrow": "⇒",
            "Leftarrow": "⇐", "Leftrightarrow": "⇔", "implies": "⟹", "iff": "⟺", "mapsto": "↦", "uparrow": "↑",
            "downarrow": "↓", "longrightarrow": "⟶", "longleftarrow": "⟵", "hookrightarrow": "↪",
            // 括号
            "langle": "⟨", "rangle": "⟩", "lceil": "⌈", "rceil": "⌉", "lfloor": "⌊", "rfloor": "⌋", "lvert": "|", "rvert": "|",
            "lVert": "‖", "rVert": "‖", "vert": "|", "Vert": "‖", "lbrace": "{", "rbrace": "}",
            // 函数名
            "sin": "sin", "cos": "cos", "tan": "tan", "cot": "cot", "sec": "sec", "csc": "csc", "arcsin": "arcsin", "arccos": "arccos",
            "arctan": "arctan", "sinh": "sinh", "cosh": "cosh", "tanh": "tanh", "log": "log", "ln": "ln", "exp": "exp",
            "lim": "lim", "max": "max", "min": "min", "sup": "sup", "inf": "inf", "det": "det", "arg": "arg", "deg": "deg",
            "gcd": "gcd", "Pr": "Pr", "argmax": "argmax", "argmin": "argmin",
            "cdotp": "·", "colon": ":", "checkmark": "✓",
        ]

        static let sup: [Character: Character] = [
            "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
            "+": "⁺", "-": "⁻", "−": "⁻", "=": "⁼", "(": "⁽", ")": "⁾", "n": "ⁿ", "i": "ⁱ", "a": "ᵃ", "b": "ᵇ", "c": "ᶜ",
            "d": "ᵈ", "e": "ᵉ", "f": "ᶠ", "g": "ᵍ", "h": "ʰ", "j": "ʲ", "k": "ᵏ", "l": "ˡ", "m": "ᵐ", "o": "ᵒ", "p": "ᵖ",
            "r": "ʳ", "s": "ˢ", "t": "ᵗ", "u": "ᵘ", "v": "ᵛ", "w": "ʷ", "x": "ˣ", "y": "ʸ", "z": "ᶻ", "T": "ᵀ",
            "′": "′", "*": "*", "∗": "*",
        ]

        static let sub: [Character: Character] = [
            "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
            "+": "₊", "-": "₋", "−": "₋", "=": "₌", "(": "₍", ")": "₎", "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ",
            "k": "ₖ", "l": "ₗ", "m": "ₘ", "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
        ]

        static let bb: [Character: Character] = [
            "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "P": "ℙ", "E": "𝔼", "1": "𝟙",
        ]

        /// 行内公式：$…$（不是 $$、不是 $5 这样的金额）和 \(…\)；返回 [(是否公式, 文本)]
        static func splitInline(_ s: String) -> [(math: Bool, text: String)] {
            guard s.contains("$") || s.contains("\\(") else { return [(false, s)] }
            var out: [(Bool, String)] = []
            var buf = ""
            let c = Array(s)
            var i = 0
            var inCode = false
            while i < c.count {
                let ch = c[i]
                if ch == "`" { inCode.toggle(); buf.append(ch); i += 1; continue }
                if !inCode, ch == "\\", i + 1 < c.count, c[i + 1] == "(" {
                    if let j = find(c, from: i + 2, close: ["\\", ")"]) {
                        if !buf.isEmpty { out.append((false, buf)); buf = "" }
                        out.append((true, String(c[(i + 2)..<j])))
                        i = j + 2; continue
                    }
                }
                if !inCode, ch == "$", !(i + 1 < c.count && c[i + 1] == "$"), !(i > 0 && c[i - 1] == "\\") {
                    // 开头后面不能是空白或数字（$5、$ 10 是金额）
                    if i + 1 < c.count, !c[i + 1].isWhitespace, !c[i + 1].isNumber || hasTeX(c, from: i + 1) {
                        var j = i + 1
                        while j < c.count, c[j] != "$" || c[j - 1] == "\\" { if c[j] == "\n" { break }; j += 1 }
                        if j < c.count, c[j] == "$", !c[j - 1].isWhitespace, !(j + 1 < c.count && c[j + 1].isNumber) {
                            if !buf.isEmpty { out.append((false, buf)); buf = "" }
                            out.append((true, String(c[(i + 1)..<j])))
                            i = j + 1; continue
                        }
                    }
                }
                buf.append(ch); i += 1
            }
            if !buf.isEmpty { out.append((false, buf)) }
            return out
        }

        private static func find(_ c: [Character], from: Int, close: [Character]) -> Int? {
            var j = from
            while j + 1 < c.count {
                if c[j] == close[0] && c[j + 1] == close[1] { return j }
                j += 1
            }
            return nil
        }

        /// $ 后面数字开头但其实是公式（如 $2^n$、$3\times 4$）
        private static func hasTeX(_ c: [Character], from: Int) -> Bool {
            var j = from
            while j < c.count, c[j] != "$", c[j] != "\n" {
                if "\\^_{}=".contains(c[j]) { return true }
                j += 1
            }
            return false
        }
    }
}
