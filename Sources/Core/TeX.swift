import Foundation

private let greek: [String: String] = {
    let names = "alpha α beta β gamma γ delta δ epsilon ϵ varepsilon ε zeta ζ eta η theta θ vartheta ϑ iota ι kappa κ lambda λ mu μ nu ν xi ξ pi π rho ρ sigma σ tau τ upsilon υ phi ϕ varphi φ chi χ psi ψ omega ω Gamma Γ Delta Δ Theta Θ Lambda Λ Xi Ξ Pi Π Sigma Σ Phi Φ Psi Ψ Omega Ω".split(separator: " ").map(String.init)
    return Dictionary(uniqueKeysWithValues: stride(from: 0, to: names.count, by: 2).map { (names[$0], names[$0 + 1]) })
}()
private let symbols = greek.merging([
    "rightarrow": "→", "to": "→", "leftarrow": "←", "leftrightarrow": "↔", "Rightarrow": "⇒", "mapsto": "↦", "times": "×", "cdot": "·", "pm": "±", "sim": "∼", "approx": "≈",
    "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠", "ll": "≪", "gg": "≫", "infty": "∞", "in": "∈", "subset": "⊂", "cup": "∪", "cap": "∩", "forall": "∀", "exists": "∃",
    "partial": "∂", "nabla": "∇", "sum": "∑", "prod": "∏", "int": "∫", "circ": "∘", "star": "⋆", "ast": "∗", "dagger": "†", "prime": "′", "ell": "ℓ", "ldots": "…", "dots": "…", "cdots": "⋯",
    "log": "log", "exp": "exp", "min": "min", "max": "max", "left": "", "right": "", "quad": " ", "qquad": " ",
]) { $1 }
private func table(_ from: String, _ to: String) -> [Character: Character] { Dictionary(uniqueKeysWithValues: zip(from, to)) }
private let raised = table("0123456789+-=()abcdefghijklmnoprstuvwxyzABDEGHIJKLMNOPRTUVWαβγδεθ∘′†∗⋆*,.", "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻᴬᴮᴰᴱᴳᴴᴵᴶᴷᴸᴹᴺᴼᴾᴿᵀᵁⱽᵂᵅᵝᵞᵟᵋᶿ°′†*⋆*,.")
private let lowered = table("0123456789+-=()aehijklmnoprstuvxβγρφχ,.", "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓᵦᵧᵨᵩᵪ,.")

private func replace(_ s: String, _ pattern: String, _ with: ([String]) -> String) -> String {
    let regex = try! NSRegularExpression(pattern: pattern), text = s as NSString
    var out = "", at = 0
    for m in regex.matches(in: s, range: NSRange(location: 0, length: text.length)) {
        out += text.substring(with: NSRange(location: at, length: m.range.location - at))
        out += with((0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : text.substring(with: m.range(at: $0)) })
        at = NSMaxRange(m.range)
    }
    return out + text.substring(from: at)
}

/// As in TeX's own rules of thumb, "$5 and $10" is money: math does not begin or end with a space, and no digit follows it.
let mathPattern = #"(?<!\\)\$(?=[^\s$])([^$]*[^\s\\$])\$(?!\d)"#

/// LaTeX as arXiv puts it in titles and abstracts, written with ordinary characters: "$\pi_{0.5}$" becomes "π₀.₅".
/// What has no such character stays legible ("x_θ"), and an unknown command stays as it is.
public func readable(_ s: String) -> String {
    guard s.utf8.contains(where: { $0 == UInt8(ascii: "$") || $0 == UInt8(ascii: "\\") }) else { return s }
    var s = s.replacingOccurrences(of: "$$", with: "$"), before = ""
    while s != before {  // innermost first
        before = s
        s = replace(s, #"\\(?:textbf|textit|textsc|texttt|textrm|textsf|text|emph|underline|mathbf|mathrm|mathcal|mathbb|mathit|mathsf|boldsymbol|bm|operatorname)\s*\{([^{}]*)\}"#) { $0[1] }
        s = replace(s, #"\\frac\s*\{([^{}]*)\}\s*\{([^{}]*)\}"#) { "\($0[1])/\($0[2])" }
        s = replace(s, #"\\sqrt\s*\{([^{}]*)\}"#) { "√\($0[1])" }
    }
    s = replace(s, #"\\([A-Za-z]+)"#) { symbols[$0[1]] ?? $0[0] }
    func scripts(_ s: String, after: String = "") -> String {
        replace(s, after + #"([\^_])(?:\{([^{}]*)\}|([^\s{}]))"#) { m in
            let text = m[2] + m[3], map = m[1] == "^" ? raised : lowered, small = text.compactMap { map[$0] }
            return small.count == text.count ? String(small) : m[1] + text
        }
    }
    s = replace(s, mathPattern) { m in replace(scripts(m[1]), #"(?<!\\)[{}]|\\[,;:! ]"#) { $0[0].count == 2 ? " " : "" } }
    s = scripts(s, after: #"(?<=[\x{370}-\x{3FF}])"#)  // written without $
    return replace(s, #"\\([%&#_$\{\} ])"#) { $0[1] }
}

/// For math in BibTeX: pdfLaTeX has no idea what a bare π is.
func texGreek(_ math: String) -> String {
    let names = Dictionary(greek.map { ($1, $0) }) { a, _ in a }
    return replace(math, #"([\x{370}-\x{3FF}])(\s*)(?=([A-Za-z])?)"#) { m in names[m[1]].map { "\\\($0)" + (m[3].isEmpty ? m[2] : " ") } ?? m[0] }
}
