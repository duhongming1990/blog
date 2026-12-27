# PowerDNS-Admin 内置 Caddy 反向代理配置（覆盖镜像默认的 8080 端口，改为 80）
# 入口脚本会执行 subvars 处理并输出到 /etc/caddy/Caddyfile；本文件不含模板变量，
# 直接由 compose 挂载到 /Caddyfile.tpl。
{
	http_port 80
	https_port 8443
}

:80 {
	@staticfiles {
		path *.jpeg *.jpg *.png *.gif *.bmp *.ico *.svg *.tif *.tiff *.css *.js *.htm *.html *.ttf *.otf *.webp *.woff *.woff2 *.txt *.csv *.rtf *.doc *.docx *.xls *.xlsx *.ppt *.pptx *.odf *.odp *.ods *.odt *.pdf *.psd *.ai *.eot *.eps *.ps *.zip *.tar *.tgz *.gz *.rar *.bz2 *.7z *.aac *.m4a *.mp3 *.mp4 *.ogg *.wav *.wma *.3gp *.avi *.flv *.m4v *.mkv *.mov *.mp4 *.mpeg *.mpg *.wmv *.exe *.iso *.dmg *.swf
	}

	log {
		output stdout
		format json
	}

	@blocked {
		path */.*
	}
	respond @blocked 404

	encode zstd gzip

	header X-Content-Type-Options "nosniff"
	header X-Frame-Options "SAMEORIGIN"
	header @staticfiles Cache-Control "public, max-age=604800, must-revalidate"
	header -Server
	header -X-Powered-By

	root * /opt/powerdns-admin/powerdnsadmin

	route {
		file_server @staticfiles {
			pass_thru
		}
		reverse_proxy 127.0.0.1:9494
	}
}
