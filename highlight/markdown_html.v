module highlight

import encoding.html
import strings

const markdown_html_elements = ['a', 'abbr', 'b', 'blockquote', 'br', 'caption', 'center', 'code',
	'dd', 'del', 'details', 'div', 'dl', 'dt', 'em', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'hr',
	'i', 'img', 'input', 'ins', 'kbd', 'li', 'ol', 'p', 'picture', 'pre', 's', 'samp', 'small',
	'span', 'strong', 'sub', 'summary', 'sup', 'table', 'tbody', 'td', 'th', 'thead', 'tfoot',
	'tr', 'u', 'ul', 'var']

const markdown_html_hidden = ['head', 'iframe', 'math', 'noembed', 'noframes', 'object', 'plaintext',
	'script', 'style', 'svg', 'template', 'textarea', 'title', 'xmp']

struct MarkdownHtmlTag {
	name       string
	end        int
	closing    bool
	attributes map[string]string
}

// Rebuild a bounded, balanced HTML fragment from allowed tags. Copy only text
// outside tags, and escape and quote every retained attribute value.
fn sanitize_markdown_html(markup string) string {
	mut output := strings.new_builder(markup.len)
	mut elements := []string{}
	mut cursor := 0
	for cursor < markup.len {
		start := markup.index_after_('<', cursor)
		if start < 0 {
			output.write_string(markup[cursor..])
			break
		}
		output.write_string(markup[cursor..start])
		if markup[start..].starts_with('<!--') {
			end := markup.index_after_('-->', start + 4)
			cursor = if end < 0 { markup.len } else { end + 3 }
			continue
		}
		tag := parse_markdown_html_tag(markup, start) or {
			output.write_string('&lt;')
			cursor = start + 1
			continue
		}
		cursor = tag.end
		if !tag.closing && tag.name in markdown_html_hidden {
			cursor = skip_markdown_html_body(markup, cursor, tag.name)
			continue
		}
		if tag.name !in markdown_html_elements {
			continue
		}
		if tag.closing {
			for i := elements.len - 1; i >= 0; i-- {
				if elements[i] == tag.name {
					for elements.len > i {
						output.write_string('</${elements.pop()}>')
					}
					break
				}
			}
			continue
		}
		if tag.name == 'input' && tag.attributes['type'].to_lower() != 'checkbox' {
			continue
		}
		if tag.name !in ['br', 'hr', 'img', 'input'] {
			if elements.len == 256 {
				continue
			}
			elements << tag.name
		}
		output.write_string('<${tag.name}')
		write_markdown_html_attributes(mut output, tag)
		output.write_u8(`>`)
	}
	for elements.len > 0 {
		output.write_string('</${elements.pop()}>')
	}
	return output.str()
}

fn parse_markdown_html_tag(markup string, start int) ?MarkdownHtmlTag {
	mut cursor := start + 1
	if cursor >= markup.len {
		return none
	}
	closing := markup[cursor] == `/`
	if closing {
		cursor++
	}
	if cursor >= markup.len || !markup[cursor].is_letter() {
		return none
	}
	name_start := cursor
	for cursor < markup.len && markdown_html_name_byte(markup[cursor]) {
		cursor++
	}
	name := markup[name_start..cursor].to_lower()
	mut attributes := map[string]string{}
	for {
		cursor = skip_markdown_html_space(markup, cursor)
		if cursor < markup.len && markup[cursor] == `/` && cursor + 1 < markup.len
			&& markup[cursor + 1] == `>` {
			cursor++
		}
		if cursor >= markup.len {
			return none
		}
		if markup[cursor] == `>` {
			break
		}
		if closing {
			return none
		}
		key_start := cursor
		for cursor < markup.len && markdown_html_name_byte(markup[cursor]) {
			cursor++
		}
		if key_start == cursor {
			return none
		}
		key := markup[key_start..cursor].to_lower()
		cursor = skip_markdown_html_space(markup, cursor)
		mut value := ''
		if cursor < markup.len && markup[cursor] == `=` {
			cursor = skip_markdown_html_space(markup, cursor + 1)
			if cursor >= markup.len {
				return none
			}
			quote := markup[cursor]
			if quote == `"` || quote == `'` {
				value_start := cursor + 1
				cursor = markup.index_after_(quote.ascii_str(), value_start)
				if cursor < 0 {
					return none
				}
				value = markup[value_start..cursor]
				cursor++
			} else {
				value_start := cursor
				for cursor < markup.len && !markdown_html_space(markup[cursor])
					&& markup[cursor] != `>` {
					if markup[cursor] in [`<`, `"`, `'`, 0x60] {
						return none
					}
					cursor++
				}
				value = markup[value_start..cursor]
			}
		}
		if key !in attributes {
			attributes[key] = value
		}
	}
	return MarkdownHtmlTag{
		name:       name
		end:        cursor + 1
		closing:    closing
		attributes: attributes
	}
}

fn markdown_html_name_byte(c u8) bool {
	return c.is_letter() || c.is_digit() || c in [`-`, `_`, `:`]
}

fn markdown_html_space(c u8) bool {
	return c in [` `, `\t`, `\r`, `\n`, `\f`]
}

fn skip_markdown_html_space(markup string, start int) int {
	mut cursor := start
	for cursor < markup.len && markdown_html_space(markup[cursor]) {
		cursor++
	}
	return cursor
}

fn skip_markdown_html_body(markup string, start int, name string) int {
	mut cursor := start
	for cursor + name.len + 2 < markup.len {
		end := markup.index_after_('</', cursor)
		if end < 0 || end + name.len + 2 >= markup.len {
			break
		}
		cursor = end + 2
		if markup[cursor..cursor + name.len].to_lower() != name {
			continue
		}
		tag := parse_markdown_html_tag(markup, end) or { continue }
		if tag.name == name {
			return tag.end
		}
	}
	return markup.len
}

fn write_markdown_html_attributes(mut output strings.Builder, tag MarkdownHtmlTag) {
	url_key := match tag.name {
		'a' { 'href' }
		'img' { 'src' }
		else { '' }
	}
	if url_key in tag.attributes {
		url := html.unescape(tag.attributes[url_key], all: true)
		if is_safe_markdown_url(url) {
			output.write_string(' ${url_key}="${html.escape(url)}"')
		}
	}
	if tag.name == 'input' {
		output.write_string(' type="checkbox" disabled')
		if 'checked' in tag.attributes {
			output.write_string(' checked')
		}
	}
	if tag.name == 'details' && 'open' in tag.attributes {
		output.write_string(' open')
	}
	for key, raw_value in tag.attributes {
		value := html.unescape(raw_value, all: true)
		if is_safe_markdown_html_attribute(tag.name, key, value) {
			output.write_string(' ${key}="${html.escape(value)}"')
		}
	}
}

fn is_safe_markdown_html_attribute(name string, key string, value string) bool {
	return match key {
		'title', 'aria-label' { true }
		'dir' { value.to_lower() in ['ltr', 'rtl', 'auto'] }
		'alt' { name == 'img' }
		'width', 'height' { name == 'img' && markdown_html_number(value.trim_string_right('%')) }
		'align' {
			name in ['div', 'p', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'table', 'td', 'th']
				&& value.to_lower() in ['left', 'center', 'right', 'justify']
		}
		'colspan', 'rowspan' { name in ['td', 'th'] && markdown_html_number(value) }
		'start' { name == 'ol' && markdown_html_number(value.trim_string_left('-')) }
		'class' {
			match name {
				'code' {
					value.starts_with('language-') && value.len <= 64
						&& value.bytes().all(markdown_html_name_byte(it) || it in [
							`+`,
							`#`,
							`.`,
						])
				}
				'li' { value == 'task-list-item' }
				'input' { value == 'task-list-item-checkbox' }
				'div' { value == 'math' }
				else { false }
			}
		}
		else { false }
	}
}

fn markdown_html_number(value string) bool {
	return value.len > 0 && value.len <= 9 && value.bytes().all(it.is_digit())
}
