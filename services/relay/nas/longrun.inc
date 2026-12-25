# LongRun Relay is an internal service on the existing IdeaLoom network.
# The public entry remains the existing molmind.cn TLS virtual host.
location = /LongRun {
    return 308 /LongRun/$is_args$args;
}

location ^~ /LongRun/v1/ws {
    resolver 127.0.0.11 valid=5s ipv6=off;
    set $longrun_ws longrun-relay:8765;
    rewrite ^/LongRun(/.*)$ $1 break;
    proxy_pass http://$longrun_ws;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 1h;
    proxy_send_timeout 1h;
    proxy_buffering off;
    proxy_redirect off;
}

location ^~ /LongRun/ {
    resolver 127.0.0.11 valid=5s ipv6=off;
    set $longrun_http longrun-relay:8766;
    rewrite ^/LongRun(/.*)$ $1 break;
    proxy_pass http://$longrun_http;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header Connection "";
    proxy_read_timeout 35s;
    proxy_buffering off;
    proxy_cache off;
    proxy_redirect off;
    add_header Cache-Control "no-store" always;
}
