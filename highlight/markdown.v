module highlight

import markdown
import strings

const markdown_shell = Lang{
	name:            'Shell'
	lang_extensions: ['sh', 'bash', 'zsh']
	line_comments:   '#'
	string_start:    ['"', "'", '`']
	keywords:        'case do done elif else esac export fi for function if in local readonly return set then trap unset until while'.split(' ')
}

pub fn convert_markdown_to_html(code string) string {
	// Extract display-math blocks (...) before rendering so md4c does not
	// mangle them; re-inject them as <div class="math"> after sanitisation.
	code2, placeholders := extract_math_blocks(code)

	rendered := markdown.to_html(code2).trim_right('\n')

	// Raw HTML is disabled in the renderer, but Markdown links and images still
	// create href/src attributes. Keep relative links and an explicit allowlist
	// of network schemes; everything else (notably javascript: and data:) loses
	// the dangerous attribute.
	sanitized := sanitize_rendered_markdown_urls(rendered)

	// Render fenced ```mermaid blocks as <pre class="mermaid"> so the client can
	// draw diagrams. md4c emits them as ordinary code blocks; rewrite them here.
	// Math placeholders are plain tokens, unaffected by the mermaid rewrite.
	mermaid_rendered := convert_mermaid_blocks(sanitized)

	return inject_math_blocks(highlight_markdown_code(mermaid_rendered), placeholders)
}

pub fn convert_repository_markdown_to_html(code string) string {
	content, math := extract_math_blocks(code)
	rendered := markdown.to_unsanitized_html(content)
	return highlight_markdown_code(sanitize_markdown_html(inject_math_blocks(rendered, math)))
}

fn highlight_markdown_code(html string) string {
	// MD4C emits this opening tag only for code blocks with a language.
	opening := '<pre><code class="language-'
	closing := '</code></pre>'
	mut out := strings.new_builder(html.len)
	mut written := 0
	mut search_from := 0
	for {
		start := html.index_after_(opening, search_from)
		if start < 0 {
			break
		}
		language_start := start + opening.len
		language_end := html.index_after_('">', language_start)
		if language_end < 0 {
			break
		}
		code_start := language_end + 2
		code_end := html.index_after_(closing, code_start)
		if code_end < 0 {
			break
		}
		search_from = code_end + closing.len
		lang := markdown_code_language(html[language_start..language_end]) or { continue }
		out.write_string(html[written..language_end])
		out.write_string(' hl_code">')
		// Decode the characters escaped by MD4C once. The lexer then escapes
		// the source as it emits HTML, preserving literal entities in code.
		source := html[code_start..code_end].replace_each([
			'&amp;',
			'&',
			'&lt;',
			'<',
			'&gt;',
			'>',
			'&quot;',
			'"',
		])
		for i, line in source.split('\n') {
			if i > 0 {
				out.write_u8(`\n`)
			}
			out.write_string(highlight_source_line(line, lang))
		}
		written = code_end
	}
	if written == 0 {
		return html
	}
	out.write_string(html[written..])
	return out.str()
}

fn markdown_code_language(label string) ?Lang {
	name := label.to_lower()
	if name == 'shell' || name in markdown_shell.lang_extensions {
		return markdown_shell
	}
	for lang in langs {
		if name == lang.name.to_lower() || name in lang.lang_extensions {
			return lang
		}
	}
	return none
}

struct MathBlock {
	placeholder string
	html        string
}

fn extract_math_blocks(code string) (string, []MathBlock) {
	mut out := code
	mut blocks := []MathBlock{}
	mut i := 0
	delimiter := '$' + '$'
	mut placeholder_prefix := 'GITLY_MATH_BLOCK_'
	for out.contains(placeholder_prefix) {
		placeholder_prefix += '_'
	}
	for {
		start := out.index(delimiter) or { break }
		end := out.index_after_(delimiter, start + delimiter.len)
		if end < 0 {
			break
		}
		content := out[start + delimiter.len..end]
		placeholder := '${placeholder_prefix}${i}TOKEN'
		blocks << MathBlock{
			placeholder: placeholder
			html:        '<div class="math">${escape_html(content.trim_space())}</div>'
		}
		out = out[..start] + placeholder + out[end + delimiter.len..]
		i++
	}
	return out, blocks
}

fn inject_math_blocks(html string, blocks []MathBlock) string {
	mut out := html
	for b in blocks {
		out = out.replace(b.placeholder, b.html)
	}
	return out
}

fn convert_mermaid_blocks(html string) string {
	mut out := html
	open_marker := '<pre><code class="language-mermaid">'
	close_marker := '</code></pre>'
	mut search_from := 0
	for {
		start := out.index_after_(open_marker, search_from)
		if start < 0 {
			break
		}
		// replace the opening tag
		out = out[..start] + '<pre class="mermaid">' + out[start + open_marker.len..]
		// find the next closing marker after the new opening
		new_open_end := start + '<pre class="mermaid">'.len
		close_pos := out.index_after_(close_marker, new_open_end)
		if close_pos < 0 {
			break
		}
		// replace that specific closing marker
		out = out[..close_pos] + '</pre>' + out[close_pos + close_marker.len..]
		search_from = close_pos + '</pre>'.len
	}
	return out
}

fn sanitize_rendered_markdown_urls(html string) string {
	mut out := html
	for attribute in ['href', 'src'] {
		needle := '${attribute}="'
		mut search_from := 0
		for {
			start := out.index_after_(needle, search_from)
			if start < 0 {
				break
			}
			value_start := start + needle.len
			rel_end := out[value_start..].index('"') or { break }
			value_end := value_start + rel_end
			value := out[value_start..value_end]
			if !is_safe_markdown_url(value) {
				out = out[..start] + out[value_end + 1..]
				search_from = start
				continue
			}
			search_from = value_end + 1
		}
	}
	return out
}

fn is_safe_markdown_url(value string) bool {
	trimmed := value.trim_space()
	if trimmed == '' || trimmed.starts_with('#') || trimmed.starts_with('/')
		|| trimmed.starts_with('./') || trimmed.starts_with('../') {
		return true
	}
	mut normalized_bytes := []u8{cap: trimmed.len}
	for ch in trimmed.to_lower().bytes() {
		if ch > 0x20 && ch != 0x7f {
			normalized_bytes << ch
		}
	}
	normalized := normalized_bytes.bytestr()
	colon := normalized.index(':') or { return true }
	boundary := normalized.index_any('/?#')
	if boundary >= 0 && boundary < colon {
		return true
	}
	scheme := normalized[..colon]
	return scheme in ['http', 'https', 'mailto']
}
