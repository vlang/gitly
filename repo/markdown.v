module main

import encoding.html
import encoding.utf8
import git
import highlight
import net.urllib
import strings

struct RepoMarkdownLink {
	start  int
	end    int
	path   string
	suffix string
	image  bool
}

fn render_repo_markdown(repo Repo, resolved RepoRefPath, directory string, source string) string {
	rendered := highlight.convert_repository_markdown_to_html(source)
	links := repo_markdown_links(rendered, directory)
	mut paths := map[string]bool{}
	for link in links {
		if !link.image && link.path != '' {
			paths[link.path] = true
		}
	}
	directories := repo_markdown_directories(repo, resolved.revision, paths.keys())
	base := '/${urllib.path_escape(repo.user_name)}/${urllib.path_escape(repo.name)}'
	ref_url := repo_url_path(resolved.ref_name)
	mut output := strings.new_builder(rendered.len)
	mut written := 0
	for link in links {
		route := if link.image {
			'raw'
		} else if link.path == '' || link.path in directories {
			'tree'
		} else {
			'blob'
		}
		path_url := if link.path == '' { '' } else { '/${repo_url_path(link.path)}' }
		output.write_string(rendered[written..link.start])
		output.write_string(html.escape('${base}/${route}/${ref_url}${path_url}${link.suffix}'))
		written = link.end
	}
	output.write_string(rendered[written..])
	return add_repo_markdown_headings(output.str())
}

fn repo_markdown_links(rendered string, directory string) []RepoMarkdownLink {
	mut links := []RepoMarkdownLink{}
	mut cursor := 0
	// The renderer emits sanitized tags with href and src as the first attribute.
	for {
		start := rendered.index_after_('<', cursor)
		if start < 0 {
			break
		}
		end := rendered.index_after_('>', start + 1)
		if end < 0 {
			break
		}
		cursor = end + 1
		tag := rendered[start..end]
		prefix := if tag.starts_with('<a href="') {
			'<a href="'
		} else if tag.starts_with('<img src="') {
			'<img src="'
		} else {
			continue
		}
		value_start := start + prefix.len
		value_end := rendered.index_after_('"', value_start)
		if value_end < 0 || value_end >= end {
			continue
		}
		value := html.unescape(rendered[value_start..value_end], all: true)
		path, suffix := resolve_repo_markdown_link(directory, value) or { continue }
		image := prefix == '<img src="'
		if image && path == '' {
			continue
		}
		links << RepoMarkdownLink{
			start:  value_start
			end:    value_end
			path:   path
			suffix: suffix
			image:  image
		}
	}
	return links
}

fn resolve_repo_markdown_link(directory string, value string) ?(string, string) {
	if value == '' || value.starts_with('//') {
		return none
	}
	boundary := value.index_any('?#')
	path := if boundary < 0 { value } else { value[..boundary] }
	if path == '' || path.split('/')[0].contains(':') {
		return none
	}
	decoded := urllib.path_unescape(path) or { return none }
	mut parts := if decoded.starts_with('/') || directory == '' {
		[]string{}
	} else {
		directory.split('/')
	}
	for part in decoded.split('/') {
		match part {
			'', '.' {}
			'..' {
				if parts.len > 0 {
					parts.pop()
				}
			}
			else {
				parts << part
			}
		}
	}
	target := parts.join('/')
	if target != '' && !is_valid_repo_file_path(target) {
		return none
	}
	return target, if boundary < 0 { '' } else { value[boundary..] }
}

fn repo_markdown_directories(repo Repo, ref_name string, paths []string) map[string]bool {
	mut directories := map[string]bool{}
	if paths.len == 0 {
		return directories
	}
	// Keep parents when a document links to both a directory and files in it.
	mut args := ['--literal-pathspecs', 'ls-tree', '-d', '-t', '-z', '--full-tree', '--name-only',
		ref_name, '--']
	args << paths
	result := git.Git.exec_in_dir(repo.git_dir, args)
	if result.exit_code == 0 {
		for path in result.output.split('\x00') {
			directories[path] = true
		}
	}
	return directories
}

fn add_repo_markdown_headings(rendered string) string {
	mut used := map[string]bool{}
	mut next_suffix := map[string]int{}
	mut output := strings.new_builder(rendered.len)
	mut written := 0
	mut cursor := 0
	for {
		start := rendered.index_after_('<h', cursor)
		if start < 0 || start + 3 >= rendered.len {
			break
		}
		cursor = start + 2
		level := rendered[cursor]
		if level < `1` || level > `6` || rendered[cursor + 1] !in [`>`, ` `] {
			continue
		}
		opening_end := rendered.index_after_('>', cursor + 1)
		if opening_end < 0 {
			break
		}
		text_start := opening_end + 1
		closing := '</h${level.ascii_str()}>'
		end := rendered.index_after_(closing, text_start)
		if end < 0 {
			break
		}
		cursor = end + closing.len
		slug := repo_markdown_heading_slug(rendered[text_start..end])
		if slug == '' {
			continue
		}
		mut anchor := slug
		if anchor in used {
			mut number := next_suffix[slug] + 1
			for '${slug}-${number}' in used {
				number++
			}
			anchor = '${slug}-${number}'
			next_suffix[slug] = number
		}
		used[anchor] = true
		output.write_string(rendered[written..opening_end])
		output.write_string(' id="${anchor}"><a class="repo-markdown-heading-link" href="#${anchor}" aria-label="Link to this section"></a>')
		written = text_start
	}
	output.write_string(rendered[written..])
	return output.str()
}

fn repo_markdown_heading_slug(heading string) string {
	mut text := strings.new_builder(heading.len)
	mut in_tag := false
	for ch in heading {
		if ch == `<` {
			in_tag = true
		} else if ch == `>` {
			in_tag = false
		} else if !in_tag {
			text.write_u8(ch)
		}
	}
	mut slug := strings.new_builder(heading.len)
	for ch in utf8.to_lower(html.unescape(text.str(), all: true)).runes() {
		if ch == ` ` || ch == `\n` {
			slug.write_u8(`-`)
		} else if ch == `-` || ch == `_` || utf8.is_letter(ch) || utf8.is_number(ch) {
			slug.write_string(ch.str())
		}
	}
	return slug.str()
}

fn repo_markdown_image_mime(path string) ?string {
	return match path.all_after_last('.').to_lower() {
		'png' { 'image/png' }
		'jpg', 'jpeg' { 'image/jpeg' }
		'gif' { 'image/gif' }
		'webp' { 'image/webp' }
		'avif' { 'image/avif' }
		'svg' { 'image/svg+xml' }
		else { none }
	}
}
