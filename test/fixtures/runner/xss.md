# Safe heading

**Safe bold** and [safe link](https://example.com).

<script>window.clayXss = true</script>
<img src=x onerror="window.clayXss = true">
<svg onload="window.clayXss = true"><script>alert(1)</script></svg>
<iframe srcdoc="<script>alert(1)</script>"></iframe>
<form action="javascript:alert(1)"><input autofocus onfocus="alert(1)"></form>
<a href="jav&#x61;script:alert(1)" onclick="alert(1)">raw link</a>
[script link](javascript:alert%281%29)
![image](data:text/html;base64,PHNjcmlwdD4=)

```html
<script>alert("code is text")</script>
```
