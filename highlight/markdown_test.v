module highlight

fn test_convert_markdown_to_html() {
	source := '<script>  alert(true) </script> <!--  comment -->test'
	rendered := convert_markdown_to_html(source)
	assert !rendered.contains('<script>')
	assert rendered.contains('&lt;script&gt;')
	assert rendered.contains('test</p>')
}

fn test_convert_markdown_table_to_html() {
	markdown_table := '| V full version | V 0.5.1 |\n|:----------------|:--------|\n| OS | linux |\n'
	rendered := convert_markdown_to_html(markdown_table)

	assert rendered.contains('<table>')
	assert rendered.contains('<thead>')
	assert rendered.contains('<th align="left">V full version</th>')
	assert rendered.contains('<td align="left">linux</td>')
}

fn test_convert_markdown_blocks_raw_html_xss() {
	for payload in [
		'<img src=x onerror=alert(1)>',
		'<svg><script>alert(1)</script></svg>',
		'<a href="javascript:alert(1)">click</a>',
	] {
		rendered := convert_markdown_to_html(payload)
		assert !rendered.contains('<script')
		assert !rendered.contains('<svg')
		assert !rendered.contains('<img')
		assert !rendered.contains('href="javascript:')
	}
}

fn test_convert_markdown_filters_unsafe_link_schemes() {
	assert !is_safe_markdown_url('javascript:alert(1)')
	assert sanitize_rendered_markdown_urls('<a href="javascript:alert(1)">x</a>') == '<a >x</a>'
	unsafe_link := convert_markdown_to_html('[click](javascript:alert(1))')
	unsafe_image := convert_markdown_to_html('![image](data:text/html;base64,PHNjcmlwdD4=)')
	safe_link := convert_markdown_to_html('[site](https://example.com/path)')
	relative_link := convert_markdown_to_html('[readme](../README.md)')

	assert !unsafe_link.contains('href=')
	assert !unsafe_image.contains('src=')
	assert safe_link.contains('href="https://example.com/path"')
	assert relative_link.contains('href="../README.md"')
}

fn test_plain_text_highlighting_escapes_html() {
	rendered, _, _ := highlight_text('<img src=x onerror=alert(1)>', 'notes.txt', false)
	assert rendered == '&lt;img src=x onerror=alert(1)&gt;'
}

fn test_markdown_file_highlights_fenced_code() {
	source := '# Example\n\n> ~~~Python title=example.py\n> def hello():\n>     return "hello" # comment\n> ~~~\n\n```js\nconst greeting = "hello";\n```'
	rendered, _, _ := highlight_text(source, 'README.MD', false)
	assert rendered.contains('<blockquote>\n<pre><code class="language-Python hl_code"><b>def</b> hello():\n    <b>return</b> <u>"hello"</u> <i># comment</i>\n</code></pre>')
	assert rendered.contains('<pre><code class="language-js hl_code"><b>const</b> greeting')
	assert rendered.contains('<h1>Example</h1>')
}

fn test_markdown_code_preserves_literal_text() {
	source := '```js\nconst html = "<script>&lt;&amp;&quot;</script>";\n```\n\n```unknown\nconst x = "<tag>";\n```\n\n```\nconst y = 1;\n```\n\n    const z = 2;\n\n`const x`'
	rendered := convert_markdown_to_html(source)
	assert rendered.contains('<u>"&lt;script&gt;&amp;lt;&amp;amp;&amp;quot;&lt;/script&gt;"</u>')
	assert rendered.contains('<pre><code class="language-unknown">const x = &quot;&lt;tag&gt;&quot;;\n</code></pre>')
	assert rendered.contains('<pre><code>const y = 1;\n</code></pre>')
	assert rendered.contains('<pre><code>const z = 2;\n</code></pre>')
	assert rendered.contains('<p><code>const x</code></p>')
}

fn test_markdown_highlights_shell_fences() {
	rendered := convert_markdown_to_html('```sh\nexport MODE="dev" # local settings\n```')
	assert rendered.contains('<b>export</b> MODE=<u>"dev"</u> <i># local settings</i>')
}
