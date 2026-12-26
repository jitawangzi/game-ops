"""VictoriaLogs 只读查询后端实现（零第三方依赖）。"""

from __future__ import annotations

import gzip
import http.client
import io
import json
import re
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from datetime import datetime, timedelta, timezone
from typing import Any

from .base import LogBackend

_SECRET_KEY_NAMES = (
    r"passwords?|passwd|pwd|passphrase|jwt|tokens?|access[-_]?token|refresh[-_]?token|access[-_]?keys?(?:[-_]?id)?|secrets?|secret[-_]?access[-_]?key|"
    r"secret[-_]?keys?|app[-_]?secret|mch[-_]?key|partner[-_]?key|"
    r"x[-_]?api[-_]?key|api[-_]?keys?|api[-_]?v3[-_]?key|private[-_]?keys?|encoding[-_]?aes[-_]?key|"
    r"aes[-_]?key|rsa[-_]?key|signing[-_]?keys?|authorized[-_]?keys?|master[-_]?keys?|encryption[-_]?keys?|"
    r"pay[-_]?sig(?:n)?|session[-_]?keys?|passport[-_]?session[-_]?id|session[-_]?ids?|"
    r"js[-_]?code|jsapi[-_]?tickets?|ticket|receipt(?:[-_]?data)?|credentials?|authorization|(?:set[-_]?)?cookies?"
)
_SECRET_KEY_INDEX = r'''(?:(?:\\?\[|%(?:25)?5[bB])(?:\\?["']|%(?:25)?2[27])?[A-Za-z0-9_. -]{0,64}(?:\\?["']|%(?:25)?2[27])?(?:\\?\]|%(?:25)?5[dD]))?'''
_SECRET_KEY_WRAP_CLOSE = r"(?:\\?\]|%(?:25)?5[dD])?"
_SECRET_SEP = r"(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*(?:[:=]|%(?:25)?3[aAdD]|\\{1,2}u003[aAdD])(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*"
_SECRET_LIST_OPEN = r"(?:(?:\\?\[|%(?:25)?5[bB])(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*)?"
_SECRET_AUTH_SCHEME = (
    r"(?:(?:Bearer|Basic|Digest|Token|Api[-_]?Key|JWT|Negotiate|NTLM|OAuth|MAC|Hawk|Bot|SharedAccessSignature|HOBA|SCRAM-SHA-(?:256|1)(?:-PLUS)?|Vapid|Signature|AWS4-HMAC-SHA256(?:-[A-Z0-9-]+)?|WECHATPAY2-[A-Z0-9-]+|TC3-HMAC-SHA256|ACS3-HMAC-SHA256|HMAC(?:-[A-Z0-9-]+)?|SigV4)"
    r"(?:[ \t\f\x0b]+|%(?:25)?(?:20|09)))?"
)
# 三端统一使用显式 ASCII 空白类 [ \t\r\n\f\x0b] 消除 Python/Rust/Java 对 \s 的 Unicode 语义差异；
# 普通引号值有意在 \r\n 处终止，防止未闭合引号误吞后续多行堆栈（多行私钥由 _SECRET_PEM_KEY_PATTERN 专责兜底）；
# 无引号值在 %26 处截断以兼容嵌套二次编码 query 参数分隔，同时在 %22/%27/%2522/%2527 处截断保留编码闭合引号，仅首字符排除 [ 以保留未闭合数组结构而不截断正文内 [。
_SECRET_UNQUOTED_VAL = r'''(?:[^& \t\r\n\f\x0b,;"'\\\[\{\}\)\]%|][^& \t\r\n\f\x0b,;"'\\\}\)\]%|]*(?:(?:\\[^nrt"'\\ \t\r\n\f\x0b&,;\}\)\]\|]|%[^25 \t\r\n\f\x0b&|]|%2[^2567 \t\r\n\f\x0b&|]|%5[^dD \t\r\n\f\x0b&|]|%25[^25 \t\r\n\f\x0b&|]|%252[^267 \t\r\n\f\x0b&|]|%255[^dD \t\r\n\f\x0b&|])[^& \t\r\n\f\x0b,;"'\\\}\)\]%|]*){0,128}|(?:\\[^nrt"'\\\[\{ \t\r\n\f\x0b&,;\}\)\]\|]|%[^25 \t\r\n\f\x0b&|]|%2[^2567 \t\r\n\f\x0b&|]|%5[^bBdD \t\r\n\f\x0b&|]|%25[^25 \t\r\n\f\x0b&|]|%252[^267 \t\r\n\f\x0b&|]|%255[^bBdD \t\r\n\f\x0b&|])[^& \t\r\n\f\x0b,;"'\\\}\)\]%|]*(?:(?:\\[^nrt"'\\ \t\r\n\f\x0b&,;\}\)\]\|]|%[^25 \t\r\n\f\x0b&|]|%2[^2567 \t\r\n\f\x0b&|]|%5[^dD \t\r\n\f\x0b&|]|%25[^25 \t\r\n\f\x0b&|]|%252[^267 \t\r\n\f\x0b&|]|%255[^dD \t\r\n\f\x0b&|])[^& \t\r\n\f\x0b,;"'\\\}\)\]%|]*){0,127})'''
_SECRET_ENC_DQ_VAL = r'''(?:[^&\r\n\f\x0b;"'\\\}\)\]%]+(?:(?:%5[cC]%2[25cC]|%[^25\r\n\f\x0b&]|%2[^26\r\n\f\x0b&]|%5[^cC\r\n\f\x0b&])[^&\r\n\f\x0b;"'\\\}\)\]%]*){0,64}|(?:(?:%5[cC]%2[25cC]|%[^25\r\n\f\x0b&]|%2[^26\r\n\f\x0b&]|%5[^cC\r\n\f\x0b&])[^&\r\n\f\x0b;"'\\\}\)\]%]*){1,64})'''
_SECRET_ENC_SQ_VAL = r'''(?:[^&\r\n\f\x0b;"'\\\}\)\]%]+(?:(?:%5[cC]%2[75cC]|%[^25\r\n\f\x0b&]|%2[^67\r\n\f\x0b&]|%5[^cC\r\n\f\x0b&])[^&\r\n\f\x0b;"'\\\}\)\]%]*){0,64}|(?:(?:%5[cC]%2[75cC]|%[^25\r\n\f\x0b&]|%2[^67\r\n\f\x0b&]|%5[^cC\r\n\f\x0b&])[^&\r\n\f\x0b;"'\\\}\)\]%]*){1,64})'''
_SECRET_DENC_DQ_VAL = r'''(?:[^&\r\n\f\x0b;"'\\\}\)\]%]+(?:(?:%255[cC]%252[2cC]|%[^2\r\n\f\x0b&]|%2[^56\r\n\f\x0b&]|%25[^25\r\n\f\x0b&]|%252[^26\r\n\f\x0b&]|%255[^cC\r\n\f\x0b&])[^&\r\n\f\x0b;"'\\\}\)\]%]*){0,64}|(?:(?:%255[cC]%252[2cC]|%[^2\r\n\f\x0b&]|%2[^56\r\n\f\x0b&]|%25[^25\r\n\f\x0b&]|%252[^26\r\n\f\x0b&]|%255[^cC\r\n\f\x0b&])[^&\r\n\f\x0b;"'\\\}\)\]%]*){1,64})'''
_SECRET_DENC_SQ_VAL = r'''(?:[^&\r\n\f\x0b;"'\\\}\)\]%]+(?:(?:%255[cC]%252[7cC]|%[^2\r\n\f\x0b&]|%2[^56\r\n\f\x0b&]|%25[^25\r\n\f\x0b&]|%252[^67\r\n\f\x0b&]|%255[^cC\r\n\f\x0b&])[^&\r\n\f\x0b;"'\\\}\)\]%]*){0,64}|(?:(?:%255[cC]%252[7cC]|%[^2\r\n\f\x0b&]|%2[^56\r\n\f\x0b&]|%25[^25\r\n\f\x0b&]|%252[^67\r\n\f\x0b&]|%255[^cC\r\n\f\x0b&])[^&\r\n\f\x0b;"'\\\}\)\]%]*){1,64})'''
_SECRET_COOKIE_VAL = rf'''(?:"[^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){{0,64}}"?|'[^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){{0,64}}'?|\\"[^"\\\r\n]*(?:(?:\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){{0,64}}(?:\\")?|{_SECRET_AUTH_SCHEME}{_SECRET_UNQUOTED_VAL})'''
_SECRET_COOKIE_EXPIRES = (
    r"Expires=(?:[A-Za-z]{3,9},[ \t]{0,2})?[0-9]{1,2}[ \t-][A-Za-z]{3}[ \t-][0-9]{2,4}"
    r"[ \t]{1,2}[0-9]{1,2}:[0-9]{2}:[0-9]{2}[ \t]{0,2}(?:(?:GMT|UTC)(?:[+-][0-9]{2}:?[0-9]{2})?|Z|[+-][0-9]{2}:?[0-9]{2})"
)
_SECRET_COOKIE_CONT = (
    rf'''(?:[ \t]{{0,8}};[ \t;]{{0,8}}(?:(?:[A-Za-z0-9_.-]{{1,32}}(?:[ \t]*=)?|[A-Za-z0-9_.-]{{1,32}}[ \t]*=[ \t]*[^; \t,\r\n"'\}}\)\]\|]{{1,32}}[ \t]+[^;,\r\n"'\}}\)\]\|]{{1,64}})[ \t]{{0,8}};[ \t;]{{0,8}}){{0,16}}'''
    rf'''(?:{_SECRET_COOKIE_EXPIRES}|[A-Za-z0-9_.-]+[ \t]*=[ \t]*{_SECRET_COOKIE_VAL}|"[^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){{0,64}}"(?:[ \t]*[:=][ \t]*{_SECRET_COOKIE_VAL})?|'[^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){{0,64}}'(?:[ \t]*[:=][ \t]*{_SECRET_COOKIE_VAL})?|\\"[^"\\\r\n]*(?:(?:\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){{0,64}}\\"(?:[ \t]*[:=][ \t]*{_SECRET_COOKIE_VAL})?))'''
)
_SECRET_STRUCTURED_AUTH_VAL = r'''(?:"[^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){0,64}"|\\{3}"[^"\\\r\n]*(?:(?:\\{7}"|\\{5}"|\\\\\\\\|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){0,64}\\{3}"|\\\\"[^"\\\r\n]*(?:(?:\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){0,64}\\\\"|\\"[^"\\\r\n]*(?:(?:\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){0,64}\\"|'[^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){0,64}'|%22[^& \t\r\n\f\x0b;"'\\\}\)\]%|]*(?:(?:%[^2 \t\r\n\f\x0b&|]|%2[^2 \t\r\n\f\x0b&|])[^& \t\r\n\f\x0b;"'\\\}\)\]%|]*){0,64}%22|%2522[^& \t\r\n\f\x0b;"'\\\}\)\]%|]*(?:(?:%[^2 \t\r\n\f\x0b&|]|%2[^5 \t\r\n\f\x0b&|]|%25[^2 \t\r\n\f\x0b&|]|%252[^2 \t\r\n\f\x0b&|])[^& \t\r\n\f\x0b;"'\\\}\)\]%|]*){0,64}%2522|[^&, \t\r\n\f\x0b;"'\\\[\}\)\]%|]+(?:(?:%[^2 \t\r\n\f\x0b&|]|%2[^0256cC \t\r\n\f\x0b&|]|%25[^2 \t\r\n\f\x0b&|]|%252[^026cC \t\r\n\f\x0b&|])[^&, \t\r\n\f\x0b;"'\\\[\}\)\]%|]*){0,64}|(?:(?:%[^2 \t\r\n\f\x0b&|]|%2[^0256cC \t\r\n\f\x0b&|]|%25[^2 \t\r\n\f\x0b&|]|%252[^026cC \t\r\n\f\x0b&|])[^&, \t\r\n\f\x0b;"'\\\[\}\)\]%|]*){1,64})'''
_SECRET_STRUCTURED_AUTH_PAIR = rf'''(?:SignedHeaders(?:[ \t]|%(?:25)?(?:20|09))*(?:=|%(?:25)?3[dD])(?:[ \t]|%(?:25)?(?:20|09))*(?:[A-Za-z0-9_;-]*(?:%(?:25)?3[bB][A-Za-z0-9_;-]*){{0,64}})|[A-Za-z0-9_.-]+(?:[ \t]|%(?:25)?(?:20|09))*(?:=|%(?:25)?3[dD])(?:[ \t]|%(?:25)?(?:20|09))*{_SECRET_STRUCTURED_AUTH_VAL})'''
_SECRET_STRUCTURED_AUTH_COMMA_KEY = r"(?:Credential|Signature|HashedRequestPayload|Headers|AccessKeyId|Date|Expires|oauth_[A-Za-z0-9_.-]*|mchid|nonce_str|timestamp|serial_no|sr|sig|se|skn|sp|st|sv|si|sip|spr|rscd|rsce|rscl|rsct|realm|nonce|mac|ts|ext|app|dlg|id|hash|bodyhash|qop|nc|cnonce|response|uri|username|opaque|algorithm|userhash|domain|stale|charset|sid|data|result|challenge|t|k|keyId|[A-Za-z0-9_.-]*(?:tok(?:en)?|secret|key|pass|pwd|sig|auth|cred|digest|hmac)[A-Za-z0-9_.-]*)"
_SECRET_STRUCTURED_AUTH_CONT_PAIR = rf'''(?:SignedHeaders(?:[ \t]|%(?:25)?(?:20|09))*(?:=|%(?:25)?3[dD])(?:[ \t]|%(?:25)?(?:20|09))*(?:[A-Za-z0-9_;-]*(?:%(?:25)?3[bB][A-Za-z0-9_;-]*){{0,64}})|{_SECRET_STRUCTURED_AUTH_COMMA_KEY}(?:[ \t]|%(?:25)?(?:20|09))*(?:=|%(?:25)?3[dD])(?:[ \t]|%(?:25)?(?:20|09))*{_SECRET_STRUCTURED_AUTH_VAL})'''
_SECRET_STRUCTURED_AUTH_SEMI_KEY = r"(?:oauth_[A-Za-z0-9_.-]*|mchid|nonce_str|timestamp|serial_no|sr|sig|se|skn|sp|st|sv|si|sip|spr|rscd|rsce|rscl|rsct|realm|nonce|mac|signature|ts|ext|app|dlg|id|hash|qop|nc|cnonce|response|uri|username|opaque|algorithm|sid|data|result|challenge|t|k|keyId|[A-Za-z0-9_.-]*(?:tok(?:en)?|secret|key|pass|pwd|sig|auth|cred)[A-Za-z0-9_.-]*)"
_SECRET_SINGLE_ENC_USER_ESC = r"(?:%[^234 \t\r\n\f\x0b&]|%2[^36f \t\r\n\f\x0b&]|%3[^af \t\r\n\f\x0b&]|%4[^0 \t\r\n\f\x0b&])"
_SECRET_SINGLE_ENC_PASS_ESC = r"(?:%[^23 \t\r\n\f\x0b&]|%2[^36f \t\r\n\f\x0b&]|%3[^f \t\r\n\f\x0b&])"
_SECRET_DOUBLE_ENC_USER_ESC = r"(?:%[^234 \t\r\n\f\x0b&]|%2[^356f \t\r\n\f\x0b&]|%3[^af \t\r\n\f\x0b&]|%4[^0 \t\r\n\f\x0b&]|%25[^234 \t\r\n\f\x0b&]|%252[^36f \t\r\n\f\x0b&]|%253[^af \t\r\n\f\x0b&]|%254[^0 \t\r\n\f\x0b&])"
_SECRET_DOUBLE_ENC_PASS_ESC = r"(?:%[^2 \t\r\n\f\x0b&]|%2[^5 \t\r\n\f\x0b&]|%25[^23 \t\r\n\f\x0b&]|%252[^36f \t\r\n\f\x0b&]|%253[^f \t\r\n\f\x0b&])"
_SECRET_DQ_ITEM = r'''[^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){0,64}'''
_SECRET_DQ_U_ITEM = r'''[^"\\\r\n]*(?:(?:\\[^u\\\r\n]|\\u[^0\r\n]|\\u0[^0\r\n]|\\u00[^2\r\n]|\\u002[^2\r\n]|\\\\[^u\\\r\n]|\\\\u[^0\r\n]|\\\\u0[^0\r\n]|\\\\u00[^2\r\n]|\\\\u002[^2\r\n]|\\\\\\\\)[^"\\\r\n]*){0,64}'''
_SECRET_SQ_ITEM = r'''[^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){0,64}'''
_SECRET_SQ_U_ITEM = r'''[^'\\\r\n]*(?:(?:\\[^u\\\r\n]|\\u[^0\r\n]|\\u0[^0\r\n]|\\u00[^2\r\n]|\\u002[^7\r\n]|\\\\[^u\\\r\n]|\\\\u[^0\r\n]|\\\\u0[^0\r\n]|\\\\u00[^2\r\n]|\\\\u002[^7\r\n]|\\\\\\\\)[^'\\\r\n]*){0,64}'''
_SECRET_ESC_DQ_ITEM = r'''[^"\\\r\n]*(?:(?:\\{7}"|\\{5}"|\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){0,64}'''
_SECRET_ESC_SQ_ITEM = r'''[^'\\\r\n]*(?:(?:\\{7}'|\\{5}'|\\\\\\\\|\\\\\\'|\\\\[^'\\\r\n]|\\[^'\\\r\n])[^'\\\r\n]*){0,64}'''
_SECRET_ESC_DQ_LIST_ITEM = r'''[^"\\\r\n]*(?:(?:\\{7}"|\\{5}"|\\\\\\\\|\\\\\\"[^,\]\\\r\n]|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){0,64}'''
_SECRET_ESC_SQ_LIST_ITEM = r'''[^'\\\r\n]*(?:(?:\\{7}'|\\{5}'|\\\\\\\\|\\\\\\'[^,\]\\\r\n]|\\\\[^'\\\r\n]|\\[^'\\\r\n])[^'\\\r\n]*){0,64}'''
_SECRET_TRIPLE_ESC_DQ_ITEM = r'''[^"\\\r\n]*(?:(?:\\{7}"|\\{5}"|\\\\\\\\|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){0,64}'''
_SECRET_TRIPLE_ESC_SQ_ITEM = r'''[^'\\\r\n]*(?:(?:\\{7}'|\\{5}'|\\\\\\\\|\\\\[^'\\\r\n]|\\[^'\\\r\n])[^'\\\r\n]*){0,64}'''
_SECRET_LIST_QUOTED_ITEM = rf'''(?:"{_SECRET_DQ_ITEM}"|'{_SECRET_SQ_ITEM}'|\\"{_SECRET_ESC_DQ_ITEM}\\"|\\'{_SECRET_ESC_SQ_ITEM}\\')'''
_SECRET_PREFIX_BOUNDARY = r"(?:^|\\[nrt]|%(?:25)?(?:2[026789bBcCfF]|0[9adAD]|3[aAbBdDfF]|5[bBcC])|[^A-Za-z0-9_])"
_SECRET_PEM_UNCLOSED_LINE = r'''(?:(?:Proc-Type|DEK-Info|Version|Comment|Hash|Armor)[ \t]*:[^\r\n"']*|[A-Za-z0-9+/]{2,}={0,2}(?:[ \t]+[A-Za-z0-9+/]{2,}={0,2}){0,16})'''
_SECRET_PEM_NL_SEP = r"(?:[ \t]*(?:(?:\\r)?\\n|\r\n|\n|\r)[ \t]*){1,4}"

_SECRET_PEM_KEY_PATTERN = re.compile(
    r"(?is)(-----BEGIN [A-Z0-9 _-]{0,64}?PRIVATE KEY(?: BLOCK)?-----)[\s\S]*?(-----END [A-Z0-9 _-]{0,64}?PRIVATE KEY(?: BLOCK)?-----)"
)
_SECRET_PEM_UNCLOSED_KEY_PATTERN = re.compile(
    rf'''(?i)(-----BEGIN [A-Z0-9 _-]{{0,64}}?PRIVATE KEY(?: BLOCK)?-----)(?:[ \t]*{_SECRET_PEM_UNCLOSED_LINE}(?:{_SECRET_PEM_NL_SEP}{_SECRET_PEM_UNCLOSED_LINE}){{0,1024}}|{_SECRET_PEM_NL_SEP}{_SECRET_PEM_UNCLOSED_LINE}(?:{_SECRET_PEM_NL_SEP}{_SECRET_PEM_UNCLOSED_LINE}){{0,1024}})([ \t]+|(?:\\r)?\\n|\r\n|\n|\r|["',}}\)\]]|$)'''
)
_SECRET_URL_USERINFO_PATTERN = re.compile(
    r'''(?i)([a-z][a-z0-9+.-]{0,15}:(?:\\{0,7}/\\{0,7}/)(?:[^/ \t\r\n\f\x0b:@"'\\|]{0,256}:|(?:gh[pousr]_|github_pat_|glpat-|xox[baprs]-|AKIA|AIza|sk-)))[^/?# \t\r\n\f\x0b,"'\\&|]+(@|%(?:25)?40)'''
)
_SECRET_ENCODED_URL_USERINFO_SINGLE_PATTERN = re.compile(
    rf'''(?i)([a-z][a-z0-9+.-]{{0,15}}(?::|%(?:25)?3a|\\{{1,2}}u003[aA])(?:\\{{0,7}}(?:/|%2f|\\{{1,2}}u002[fF])){{2}}(?:[^/ \t\r\n\f\x0b:@"'\\&%|]{{0,256}}(?:{_SECRET_SINGLE_ENC_USER_ESC}[^/ \t\r\n\f\x0b:@"'\\&%|]{{0,64}}){{0,16}}(?::|%(?:25)?3a|\\{{1,2}}u003[aA])|(?:gh[pousr]_|github_pat_|glpat-|xox[baprs]-|AKIA|AIza|sk-)))(?:[^/?# \t\r\n\f\x0b,"'\\&%|]+(?:{_SECRET_SINGLE_ENC_PASS_ESC}[^/?# \t\r\n\f\x0b,"'\\&%|]*){{0,128}}|(?:{_SECRET_SINGLE_ENC_PASS_ESC}[^/?# \t\r\n\f\x0b,"'\\&%|]*){{1,128}})(@|%(?:25)?40|\\{{1,2}}u0040)'''
)
_SECRET_ENCODED_URL_USERINFO_DOUBLE_PATTERN = re.compile(
    rf'''(?i)([a-z][a-z0-9+.-]{{0,15}}(?::|%(?:25)?3a)(?:%252f){{2}}(?:[^/ \t\r\n\f\x0b:@"'\\&%|]{{0,256}}(?:{_SECRET_DOUBLE_ENC_USER_ESC}[^/ \t\r\n\f\x0b:@"'\\&%|]{{0,64}}){{0,16}}(?::|%(?:25)?3a)|(?:gh[pousr]_|github_pat_|glpat-|xox[baprs]-|AKIA|AIza|sk-)))(?:[^/?# \t\r\n\f\x0b,"'\\&%|]+(?:{_SECRET_DOUBLE_ENC_PASS_ESC}[^/?# \t\r\n\f\x0b,"'\\&%|]*){{0,128}}|(?:{_SECRET_DOUBLE_ENC_PASS_ESC}[^/?# \t\r\n\f\x0b,"'\\&%|]*){{1,128}})(@|%(?:25)?40)'''
)
_SECRET_QUOTED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}(?:\\?\[|%5[bB])[ \t\r\n]*"){_SECRET_DQ_ITEM}(?:"[ \t\r\n]*,[ \t\r\n]*"{_SECRET_DQ_ITEM}){{0,2048}}("[ \t\r\n]*(?:,[ \t\r\n]*)?(?:\\?\]|%5[dD]))'''
)
_SECRET_UNICODE_QUOTED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27]|\\{{1,2}}u002[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27]|\\{{1,2}}u002[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}(?:\\?\[|%5[bB]|\\{{1,2}}u005[bB])[ \t\r\n]*)(?:\\{{1,2}}u0022{_SECRET_DQ_U_ITEM}(?:\\{{1,2}}u0022[ \t\r\n]*,[ \t\r\n]*\\{{1,2}}u0022{_SECRET_DQ_U_ITEM}){{0,2048}}\\{{1,2}}u0022|\\{{1,2}}u0027{_SECRET_SQ_U_ITEM}(?:\\{{1,2}}u0027[ \t\r\n]*,[ \t\r\n]*\\{{1,2}}u0027{_SECRET_SQ_U_ITEM}){{0,2048}}\\{{1,2}}u0027)([ \t\r\n]*(?:,[ \t\r\n]*)?(?:\\?\]|%5[dD]|\\{{1,2}}u005[dD]))'''
)
_SECRET_TRIPLE_ESCAPED_QUOTED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}\\?\[(?:[ \t\r\n]|\\[nrt])*\\{{3}}"(?:[ \t\r\n]|\\[nrt])*){_SECRET_TRIPLE_ESC_DQ_ITEM}(?:\\{{3}}"(?:[ \t\r\n]|\\[nrt])*,[ \t\r\n]*(?:\\[nrt][ \t\r\n]*)*\\{{3}}"(?:[ \t\r\n]|\\[nrt])*{_SECRET_TRIPLE_ESC_DQ_ITEM}){{0,2048}}(\\{{3}}"(?:[ \t\r\n]|\\[nrt])*(?:,(?:[ \t\r\n]|\\[nrt])*)?\\?\])'''
)
_SECRET_ESCAPED_QUOTED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}\\?\[(?:[ \t\r\n]|\\[nrt])*\\{{1,2}}"(?:[ \t\r\n]|\\[nrt])*){_SECRET_ESC_DQ_LIST_ITEM}(?:\\{{1,3}}"(?:[ \t\r\n]|\\[nrt])*,[ \t\r\n]*(?:\\[nrt][ \t\r\n]*)*\\{{1,2}}"(?:[ \t\r\n]|\\[nrt])*{_SECRET_ESC_DQ_LIST_ITEM}){{0,2048}}(\\{{1,3}}"(?:[ \t\r\n]|\\[nrt])*(?:,(?:[ \t\r\n]|\\[nrt])*)?\\?\])'''
)
_SECRET_TRIPLE_ESCAPED_SINGLE_QUOTED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}\\?\[(?:[ \t\r\n]|\\[nrt])*\\{{3}}'(?:[ \t\r\n]|\\[nrt])*){_SECRET_TRIPLE_ESC_SQ_ITEM}(?:\\{{3}}'(?:[ \t\r\n]|\\[nrt])*,[ \t\r\n]*(?:\\[nrt][ \t\r\n]*)*\\{{3}}'(?:[ \t\r\n]|\\[nrt])*{_SECRET_TRIPLE_ESC_SQ_ITEM}){{0,2048}}(\\{{3}}'(?:[ \t\r\n]|\\[nrt])*(?:,(?:[ \t\r\n]|\\[nrt])*)?\\?\])'''
)
_SECRET_ESCAPED_SINGLE_QUOTED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}\\?\[(?:[ \t\r\n]|\\[nrt])*\\{{1,2}}'(?:[ \t\r\n]|\\[nrt])*){_SECRET_ESC_SQ_LIST_ITEM}(?:\\{{1,3}}'(?:[ \t\r\n]|\\[nrt])*,[ \t\r\n]*(?:\\[nrt][ \t\r\n]*)*\\{{1,2}}'(?:[ \t\r\n]|\\[nrt])*{_SECRET_ESC_SQ_LIST_ITEM}){{0,2048}}(\\{{1,3}}'(?:[ \t\r\n]|\\[nrt])*(?:,(?:[ \t\r\n]|\\[nrt])*)?\\?\])'''
)
_SECRET_PLAIN_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}\\?\[)[ \t\r\n]*(?:\\"{_SECRET_ESC_DQ_ITEM}\\"(?:[ \t\r\n]*,[ \t\r\n]*\\"{_SECRET_ESC_DQ_ITEM}\\"){{0,2048}}[ \t\r\n]*,[ \t\r\n]*(?:[^\[\] \t\r\n,"'\\]|\\'{_SECRET_ESC_SQ_ITEM}\\'|'{_SECRET_SQ_ITEM}'|"{_SECRET_DQ_ITEM}")[^\[\]\\\r\n"']*(?:(?:{_SECRET_LIST_QUOTED_ITEM}|\\\]|\[(?:"[^"\r\n]{{0,64}}"|'[^'\r\n]{{0,64}}'|[^\[\]"'\r\n]){{0,64}}\]|\\|\r?\n)[^\[\]\\\r\n"']*){{0,512}}|[^\[\] \t\r\n"'\\][^\[\]\\\r\n"']*(?:(?:{_SECRET_LIST_QUOTED_ITEM}|\\\]|\[(?:"[^"\r\n]{{0,64}}"|'[^'\r\n]{{0,64}}'|[^\[\]"'\r\n]){{0,64}}\]|\\|\r?\n)[^\[\]\\\r\n"']*){{0,512}}|'{_SECRET_SQ_ITEM}'[^\[\]\\\r\n"']*(?:(?:{_SECRET_LIST_QUOTED_ITEM}|\\\]|\[(?:"[^"\r\n]{{0,64}}"|'[^'\r\n]{{0,64}}'|[^\[\]"'\r\n]){{0,64}}\]|\\|\r?\n)[^\[\]\\\r\n"']*){{0,512}}|"{_SECRET_DQ_ITEM}"(?:[ \t\r\n]*,[ \t\r\n]*"{_SECRET_DQ_ITEM}"){{0,2048}}[ \t\r\n]*,[ \t\r\n]*(?:[^\[\] \t\r\n",']|'{_SECRET_SQ_ITEM}')[^\[\]\\\r\n"']*(?:(?:{_SECRET_LIST_QUOTED_ITEM}|\\\]|\[(?:"[^"\r\n]{{0,64}}"|'[^'\r\n]{{0,64}}'|[^\[\]"'\r\n]){{0,64}}\]|\\|\r?\n)[^\[\]\\\r\n"']*){{0,512}}|(?:\\{{1,2}}u0022{_SECRET_DQ_U_ITEM}\\{{1,2}}u0022|\\{{1,2}}u0027{_SECRET_SQ_U_ITEM}\\{{1,2}}u0027)[ \t\r\n]*,[ \t\r\n]*[^\[\]\\\r\n"']*(?:(?:{_SECRET_LIST_QUOTED_ITEM}|\\\]|\[(?:"[^"\r\n]{{0,64}}"|'[^'\r\n]{{0,64}}'|[^\[\]"'\r\n]){{0,64}}\]|\\|\r?\n)[^\[\]\\\r\n"']*){{0,512}})(\\?\])'''
)
_SECRET_NESTED_INNER_PLAIN = r'''[^\[\]\r\n"'\\]*'''
_SECRET_NESTED_INNER_SPECIAL = r'''(?:"[^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){0,32}"|'[^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){0,32}'|\\"[^"\\\r\n]{0,256}\\"|\\'[^'\\\r\n]{0,256}\\'|\\[^"'\]\r\n])'''
_SECRET_NESTED_FLAT_ELEM = rf'''\\?\[{_SECRET_NESTED_INNER_PLAIN}(?:{_SECRET_NESTED_INNER_SPECIAL}{_SECRET_NESTED_INNER_PLAIN}){{0,128}}\\?\]'''
_SECRET_NESTED_L2_ELEM = rf'''\\?\[{_SECRET_NESTED_INNER_PLAIN}(?:(?:{_SECRET_NESTED_FLAT_ELEM}|{_SECRET_NESTED_INNER_SPECIAL}){_SECRET_NESTED_INNER_PLAIN}){{0,64}}\\?\]'''
_SECRET_NESTED_SCALAR_ELEM = r'''(?:"[^"\\\r\n]{0,256}"|'[^'\\\r\n]{0,256}'|\\"[^"\\\r\n]{0,256}\\"|\\'[^'\\\r\n]{0,256}\\'|[^\[\], \t\r\n"'\\]{1,256})'''
_SECRET_NESTED_ELEM_OR_SCALAR = rf'''(?:{_SECRET_NESTED_L2_ELEM}|{_SECRET_NESTED_SCALAR_ELEM})'''
_SECRET_NESTED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}\\?\[)[ \t\r\n]*(?:{_SECRET_NESTED_L2_ELEM}(?:[ \t\r\n]*,[ \t\r\n]*{_SECRET_NESTED_ELEM_OR_SCALAR}){{0,256}}|{_SECRET_NESTED_SCALAR_ELEM}(?:[ \t\r\n]*,[ \t\r\n]*{_SECRET_NESTED_SCALAR_ELEM}){{0,64}}[ \t\r\n]*,[ \t\r\n]*{_SECRET_NESTED_L2_ELEM}(?:[ \t\r\n]*,[ \t\r\n]*{_SECRET_NESTED_ELEM_OR_SCALAR}){{0,256}})[ \t\r\n]*(?:,[ \t\r\n]*)?(\\?\])'''
)
_SECRET_UNCLOSED_QUOTED_ATOM = r'''(?:"[^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){0,16}"|'[^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){0,16}'|\\"[^"\\\r\n]*(?:(?:\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*){0,16}\\")'''
_SECRET_UNCLOSED_INNER_ARR = r'''\\?\[[^\[\]\r\n]*\\?\]'''
_SECRET_UNCLOSED_NON_ARR_SCALAR = rf'''(?:{_SECRET_UNCLOSED_QUOTED_ATOM}|(?:[^\[\], \t\r\n"'\\]|\\[^"'\[\r\n])(?:[^\[\],\r\n]*[^\[\], \t\r\n])?)'''
_SECRET_UNCLOSED_FLAT_OR_SCALAR = rf'''(?:{_SECRET_UNCLOSED_INNER_ARR}|{_SECRET_UNCLOSED_NON_ARR_SCALAR})'''
_SECRET_UNCLOSED_NO_PCT_D_COMMA = r'''(?:[^%\r\n,\]]*(?:(?:%[^25\r\n,\]]|%2[^5\r\n,\]]|%25[^5\r\n,\]]|%255[^dD\r\n,\]]|%5[^dD\r\n,\]])[^%\r\n,\]]*){0,64})'''
_SECRET_UNCLOSED_SAME_LINE_REST = rf'''{_SECRET_UNCLOSED_NO_PCT_D_COMMA}(?:,[ \t]*(?:[^%\r\n\], \t]|%[^25\r\n,\]]|%2[^5\r\n,\]]|%25[^5\r\n,\]]|%255[^dD\r\n,\]]|%5[^dD\r\n,\]]){_SECRET_UNCLOSED_NO_PCT_D_COMMA}){{0,512}}'''
_SECRET_UNCLOSED_ML_QITEM = r'''(?:\\?"(?:[^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){0,16}\\?"|[^"\\\r\n\]]*(?:\\[^\r\n][^"\\\r\n\]]*){0,16})|\\?'(?:[^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){0,16}\\?'|[^'\\\r\n\]]*(?:\\[^\r\n][^'\\\r\n\]]*){0,16})|[^"'\[\]\r\n,=:\t\f\x0b {}\)]+)'''
_SECRET_UNCLOSED_ML_QBRACKET = r'''(?:\\?"[^"\\\r\n\]]*(?:\\[^\r\n][^"\\\r\n\]]*){0,16}\][^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){0,16}\\?"|\\?'[^'\\\r\n\]]*(?:\\[^\r\n][^'\\\r\n\]]*){0,16}\][^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){0,16}\\?')'''
_SECRET_UNCLOSED_ML_CONT = rf'''(?:,[ \t]*\r?\n[ \t]*{_SECRET_UNCLOSED_ML_QITEM}(?:[ \t]*,[ \t]*{_SECRET_UNCLOSED_ML_QITEM}){{0,16}}){{0,32}}(?:,[ \t]*)?'''
_SECRET_UNCLOSED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}(?:\\?\[|%(?:25)?5[bB]))(?:(?:[ \t]*(?:[^%\r\n\]\\"' \t]|%(?:25)?2[27]|%[^25\r\n,\]]|%2[^5\r\n,\]]|%5[^dD\r\n,\]]|%25[^5\r\n,\]]|%255[^dD\r\n,\]]|"[^%\r\n\]"]|\\"[^%\r\n\]"]|'[^%\r\n\]']|\\'[^%\r\n\]'])|[ \t]*\r?\n[ \t]*(?:[^%\r\n\]\\"' \t]|"(?:[^%*\r\n\]"]|\*[^%*\r\n\]"]|\*\*[^%*\r\n\]"]|\*\*\*[^%"\r\n\]]|\*\*\*"[ \t]*,[ \t]*(?:[^%\r\n\], \t]|\r?\n[ \t]*[^%\r\n\], \t]))|\\"[^%\r\n\]"]|'[^%\r\n\]']|\\'[^%\r\n\]'])){_SECRET_UNCLOSED_SAME_LINE_REST}|[ \t]*(?:\r?\n[ \t]*)?{_SECRET_UNCLOSED_ML_QBRACKET}(?:[ \t]*,[ \t]*{_SECRET_UNCLOSED_ML_QITEM}){{0,16}}){_SECRET_UNCLOSED_ML_CONT}(\r?\n|$)'''
)
_SECRET_UNCLOSED_NESTED_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}(?:\\?\[|%(?:25)?5[bB]))[ \t]*(?:(?:{_SECRET_UNCLOSED_NON_ARR_SCALAR}[ \t]*,[ \t]*){{0,64}}{_SECRET_UNCLOSED_INNER_ARR}(?:[ \t]*,[ \t]*{_SECRET_UNCLOSED_FLAT_OR_SCALAR}){{0,64}}(?:[ \t]*,[ \t]*)?|{_SECRET_UNCLOSED_FLAT_OR_SCALAR}(?:[ \t]*,[ \t]*{_SECRET_UNCLOSED_FLAT_OR_SCALAR}){{0,64}}(?:[ \t]*,[ \t]*(?:\r?\n[ \t]*)?(?:\\?\[){{1,3}}[^\[\]\r\n]*|[ \t]*,[ \t]*(?:{_SECRET_UNCLOSED_QUOTED_ATOM}|[^\[\]\r\n]+)))(\r?\n|\}}|$)'''
)
_SECRET_DOUBLE_ENC_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}%255[bB])(?:%2522(?:[^&\r\n\f\x0b%]|%[^2\r\n\f\x0b&]|%2[^5\r\n\f\x0b&]|%25[^2\r\n\f\x0b&]|%252[^2\r\n\f\x0b&]){{0,256}}%2522(?:%252[cC]%2522(?:[^&\r\n\f\x0b%]|%[^2\r\n\f\x0b&]|%2[^5\r\n\f\x0b&]|%25[^2\r\n\f\x0b&]|%252[^2\r\n\f\x0b&]){{0,256}}%2522){{0,64}}|%2527(?:[^&\r\n\f\x0b%]|%[^2\r\n\f\x0b&]|%2[^5\r\n\f\x0b&]|%25[^2\r\n\f\x0b&]|%252[^7\r\n\f\x0b&]){{0,256}}%2527(?:%252[cC]%2527(?:[^&\r\n\f\x0b%]|%[^2\r\n\f\x0b&]|%2[^5\r\n\f\x0b&]|%25[^2\r\n\f\x0b&]|%252[^7\r\n\f\x0b&]){{0,256}}%2527){{0,64}}|[^&\r\n\f\x0b%]+(?:(?:%[^2\r\n\f\x0b&]|%2[^5\r\n\f\x0b&]|%25[^5\r\n\f\x0b&]|%255[^dD\r\n\f\x0b&])[^&\r\n\f\x0b%]*){{0,64}}|(?:(?:%[^2\r\n\f\x0b&]|%2[^5\r\n\f\x0b&]|%25[^5\r\n\f\x0b&]|%255[^dD\r\n\f\x0b&])[^&\r\n\f\x0b%]*){{1,64}})(%255[dD])'''
)
_SECRET_SINGLE_ENC_LIST_VALUE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}%5[bB])(?:%22(?:[^&\r\n\f\x0b%]|%[^2\r\n\f\x0b&]|%2[^2\r\n\f\x0b&]){{0,256}}%22(?:%2[cC]%22(?:[^&\r\n\f\x0b%]|%[^2\r\n\f\x0b&]|%2[^2\r\n\f\x0b&]){{0,256}}%22){{0,64}}|%27(?:[^&\r\n\f\x0b%]|%[^2\r\n\f\x0b&]|%2[^7\r\n\f\x0b&]){{0,256}}%27(?:%2[cC]%27(?:[^&\r\n\f\x0b%]|%[^2\r\n\f\x0b&]|%2[^7\r\n\f\x0b&]){{0,256}}%27){{0,64}}|[^&\r\n\f\x0b%]+(?:(?:%[^5\r\n\f\x0b&]|%5[^dD\r\n\f\x0b&])[^&\r\n\f\x0b%]*){{0,64}}|(?:(?:%[^5\r\n\f\x0b&]|%5[^dD\r\n\f\x0b&])[^&\r\n\f\x0b%]*){{1,64}})(%5[dD])'''
)
_SECRET_DEEP_ESCAPED_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\{{4,16}}["'])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\{{4,16}}["'])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}\\{{4,16}}"{_SECRET_AUTH_SCHEME})(?:[^"\\\r\n]|\\[^"\\\r\n])+'''
)
_SECRET_TRIPLE_ESCAPED_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\{{3}}["'])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\{{3}}["'])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}\\{{3}}"{_SECRET_AUTH_SCHEME})(?:[^"\\\r\n]|\\{{7}}"|\\{{5}}"|\\\\\\\\|\\\\[^"\\\r\n]|\\[^"\\\r\n])+'''
)
_SECRET_MULTI_ESCAPED_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\\\["'])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\\\["'])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}\\\\"{_SECRET_AUTH_SCHEME})(?:[^"\\\r\n]|\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])+'''
)
_SECRET_ESCAPED_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["'])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["'])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}\\"{_SECRET_AUTH_SCHEME})(?:[^"\\\r\n]|\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n])+'''
)
_SECRET_DOUBLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}"{_SECRET_AUTH_SCHEME})(?:[^"\\\r\n]|\\[^\r\n])+'''
)
_SECRET_DEEP_ESCAPED_SINGLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\{{4,16}}["'])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\{{4,16}}["'])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}\\{{4,16}}'{_SECRET_AUTH_SCHEME})(?:[^'\\\r\n]|\\[^'\\\r\n])+'''
)
_SECRET_TRIPLE_ESCAPED_SINGLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\{{3}}["'])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\{{3}}["'])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}\\{{3}}'{_SECRET_AUTH_SCHEME})(?:[^'\\\r\n]|\\{{7}}'|\\{{5}}'|\\\\\\\\|\\\\[^'\\\r\n]|\\[^'\\\r\n])+'''
)
_SECRET_MULTI_ESCAPED_SINGLE_QUOTED_KV_PATTERN = re.compile(
    rf"""(?i)((?:\\\\["'])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\\\["'])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}\\\\'"""
    rf"""{_SECRET_AUTH_SCHEME})(?:[^'\\\r\n]|\\\\\\\\|\\\\\\'|\\\\[^'\\\r\n]|\\[^'\\\r\n])+"""
)
_SECRET_ESCAPED_SINGLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["'])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["'])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}\\'{_SECRET_AUTH_SCHEME})(?:[^'\\\r\n]|\\\\\\\\|\\\\\\'|\\\\[^'\\\r\n]|\\[^'\\\r\n])+'''
)
_SECRET_SINGLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}'{_SECRET_AUTH_SCHEME})(?:[^'\\\r\n]|\\[^\r\n])+'''
)
_SECRET_UNICODE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27]|\\{{1,2}}u002[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27]|\\{{1,2}}u002[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN})(?:\\{{1,2}}u0022{_SECRET_AUTH_SCHEME}{_SECRET_DQ_U_ITEM}(?:\\{{1,2}}u0022)?|\\{{1,2}}u0027{_SECRET_AUTH_SCHEME}{_SECRET_SQ_U_ITEM}(?:\\{{1,2}}u0027)?)'''
)
_SECRET_COOKIE_OBJ_ATOM = r'''(?:[^{}"'\r\n\\]|(?:"[^"\\\r\n]*(?:\\[^\r\n][^"\\\r\n]*){0,32}"|'[^'\\\r\n]*(?:\\[^\r\n][^'\\\r\n]*){0,32}'|\\"[^"\\\r\n]*(?:(?:\\\\[^"\\\r\n]|\\[^"\\\r\n])[^"\\\r\n]*)*\\")|\\[^\r\n]|\r?\n)'''
_SECRET_COOKIE_OBJ_END = r'''(?:\}|"[^"\r\n]*$|'[^'\r\n]*$|$)'''
_SECRET_COOKIE_OBJ_L1 = rf'''\{{{_SECRET_COOKIE_OBJ_ATOM}{{0,256}}{_SECRET_COOKIE_OBJ_END}'''
_SECRET_COOKIE_OBJ_L2 = rf'''\{{(?:{_SECRET_COOKIE_OBJ_ATOM}|{_SECRET_COOKIE_OBJ_L1}){{0,256}}{_SECRET_COOKIE_OBJ_END}'''
_SECRET_MULTI_COOKIE_PATTERN = re.compile(
    rf'''(?i)((?:\\?["'])?(?:set[-_]?)?cookies?(?:\\?["'])?{_SECRET_SEP}{_SECRET_LIST_OPEN})(?:\{{(?:{_SECRET_COOKIE_OBJ_ATOM}|{_SECRET_COOKIE_OBJ_L2}){{0,512}}{_SECRET_COOKIE_OBJ_END}|(?:"(?:[^"\\\r\n]|\\[^\r\n])*"|'(?:[^'\\\r\n]|\\[^\r\n])*'){_SECRET_COOKIE_CONT}{{1,64}}|(?:[A-Za-z0-9_.-]+[ \t]*=[ \t]*{_SECRET_COOKIE_VAL}|{_SECRET_UNQUOTED_VAL}){_SECRET_COOKIE_CONT}{{0,64}})'''
)
_SECRET_STRUCTURED_AUTH_PATTERN = re.compile(
    rf'''(?i)((?:\\{{0,3}}["'])?authorization(?:\\{{0,3}}["'])?{_SECRET_SEP}{_SECRET_LIST_OPEN}(?:\\{{0,3}}["'])?(?:AWS4-HMAC-SHA256(?:-[A-Z0-9-]+)?|WECHATPAY2-[A-Z0-9-]+|TC3-HMAC-SHA256|ACS3-HMAC-SHA256|HMAC(?:-[A-Z0-9-]+)?|SigV4|Digest|OAuth|MAC|Hawk|SharedAccessSignature|HOBA|SCRAM-SHA-(?:256|1)(?:-PLUS)?|Vapid|Signature)(?:[ \t\f\x0b]+|%(?:25)?(?:20|09))){_SECRET_STRUCTURED_AUTH_PAIR}(?:(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*(?:,|%(?:25)?2[cC])(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*{_SECRET_STRUCTURED_AUTH_CONT_PAIR}|(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*(?:&|%(?:25)?26)(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*(?:sr|sig|se|skn|sp|st|sv|si|sip|spr|rscd|rsce|rscl|rsct|token|signature|secret|key|pass|auth)(?:[ \t]|%(?:25)?(?:20|09))*(?:=|%(?:25)?3[dD])(?:[ \t]|%(?:25)?(?:20|09))*{_SECRET_STRUCTURED_AUTH_VAL}|(?:(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*(?:;|%(?:25)?3[bB])(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*|(?:[ \t\f\x0b]+|%(?:25)?(?:20|09))){_SECRET_STRUCTURED_AUTH_SEMI_KEY}(?:[ \t]|%(?:25)?(?:20|09))*(?:=|%(?:25)?3[dD])(?:[ \t]|%(?:25)?(?:20|09))*{_SECRET_STRUCTURED_AUTH_VAL}){{0,32}}'''
)
_SECRET_DOUBLE_ENC_DOUBLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}%2522{_SECRET_AUTH_SCHEME}){_SECRET_DENC_DQ_VAL}(%2522)'''
)
_SECRET_DOUBLE_ENC_SINGLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}%2527{_SECRET_AUTH_SCHEME}){_SECRET_DENC_SQ_VAL}(%2527)'''
)
_SECRET_SINGLE_ENC_DOUBLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}%22{_SECRET_AUTH_SCHEME}){_SECRET_ENC_DQ_VAL}(%22)'''
)
_SECRET_SINGLE_ENC_SINGLE_QUOTED_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}%27{_SECRET_AUTH_SCHEME}){_SECRET_ENC_SQ_VAL}(%27)'''
)
_SECRET_JSON_OBJ_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27]|\\{{1,2}}u002[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27]|\\{{1,2}}u002[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN})\{{(?:{_SECRET_COOKIE_OBJ_ATOM}|{_SECRET_COOKIE_OBJ_L2}){{0,512}}{_SECRET_COOKIE_OBJ_END}'''
)
_SECRET_KV_PATTERN = re.compile(
    rf'''(?i)((?:\\?["']|%(?:25)?2[27]|\\{{1,2}}u002[27])?(?:{_SECRET_KEY_NAMES}){_SECRET_KEY_INDEX}(?:\\?["']|%(?:25)?2[27]|\\{{1,2}}u002[27])?{_SECRET_KEY_WRAP_CLOSE}{_SECRET_SEP}{_SECRET_LIST_OPEN}(?:%(?:25)?2[27])?{_SECRET_AUTH_SCHEME}){_SECRET_UNQUOTED_VAL}'''
)
_SECRET_AUTH_SCHEME_REQ = (
    r"(?:Bearer|Basic|Digest|Token|Api[-_]?Key|JWT|Negotiate|NTLM|OAuth|MAC|Hawk|Bot|SharedAccessSignature|HOBA|SCRAM-SHA-(?:256|1)(?:-PLUS)?|Vapid|Signature|AWS4-HMAC-SHA256(?:-[A-Z0-9-]+)?|WECHATPAY2-[A-Z0-9-]+|TC3-HMAC-SHA256|ACS3-HMAC-SHA256|HMAC(?:-[A-Z0-9-]+)?|SigV4)"
    r"(?:[ \t\f\x0b]+|%(?:25)?(?:20|09))"
)
_SECRET_GENERIC_AUTH_TAIL_PCT = r"(?:%(?:25)?(?:[013-9A-Fa-f][0-9A-Fa-f]|2[1-9A-Fa-f]))"
_SECRET_GENERIC_AUTH_TAIL_TOKEN = (
    rf"(?:(?:[A-Za-z]{{0,64}}[0-9._~+/-][A-Za-z0-9._~+/-]{{3,}}|[A-Za-z]{{4,}}[0-9._~+/-][A-Za-z0-9._~+/-]*)(?:{_SECRET_GENERIC_AUTH_TAIL_PCT}[A-Za-z0-9._~+/-]*){{0,32}}(?:={{1,2}})?|[A-Za-z0-9._~+/-]*(?:{_SECRET_GENERIC_AUTH_TAIL_PCT}[A-Za-z0-9._~+/-]*){{1,32}}(?:={{1,2}})?|[A-Za-z]{{8,}}={{1,2}})"
)
_SECRET_GENERIC_AUTH_CUSTOM_TOKEN = (
    rf"(?:(?:[A-Za-z]{{1,64}}[0-9._~+/-][A-Za-z0-9._~+/-]{{2,}}|[0-9._~+/-]{{1,64}}[A-Za-z][A-Za-z0-9._~+/-]{{2,}})(?:{_SECRET_GENERIC_AUTH_TAIL_PCT}[A-Za-z0-9._~+/-]*){{0,32}}(?:={{1,2}})?|[A-Za-z0-9._~+/-]*(?:{_SECRET_GENERIC_AUTH_TAIL_PCT}[A-Za-z0-9._~+/-]*){{1,32}}(?:={{1,2}})?|[A-Za-z]{{8,}}={{1,2}})"
)
_SECRET_GENERIC_AUTH_CHALLENGE = (
    rf"(?:(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*(?:,|%(?:25)?2[cC])(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*(?:{_SECRET_AUTH_SCHEME_REQ}(?:{_SECRET_STRUCTURED_AUTH_PAIR}(?:(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*(?:,|%(?:25)?2[cC])(?:[ \t\f\x0b]|%(?:25)?(?:20|09))*{_SECRET_STRUCTURED_AUTH_CONT_PAIR}){{0,16}}|{_SECRET_UNQUOTED_VAL})|[A-Za-z][A-Za-z0-9_-]{{1,31}}(?:[ \t\f\x0b]+|%(?:25)?(?:20|09)){_SECRET_GENERIC_AUTH_CUSTOM_TOKEN}))"
)
_SECRET_GENERIC_AUTH_TAIL_PATTERN = re.compile(
    rf'''(?i)((?:\\?["'])?authorization(?:\\?["'])?{_SECRET_SEP}{_SECRET_LIST_OPEN})(?:{_SECRET_AUTH_SCHEME_REQ})?\*\*\*(?:(?:[ \t\f\x0b]+|%(?:25)?(?:20|09)){_SECRET_GENERIC_AUTH_TAIL_TOKEN}{_SECRET_GENERIC_AUTH_CHALLENGE}{{0,8}}|{_SECRET_GENERIC_AUTH_CHALLENGE}{{1,8}})([ \t\r\n,;%"'\}}\)\]]|$)'''
)
_SECRET_BRACKET_PATTERN = re.compile(
    rf"(?i)((?:{_SECRET_KEY_NAMES})\[)(?:[^\]\\\r\n]|\\[^\r\n])+"
)
_SECRET_JWT_PREFIX_BOUNDARY = r"(?:^|\\[nrt]|%(?:25)?(?:2[026789bBcCfF]|0[9adAD]|3[aAbBdDfF]|5[bBcC])|[^A-Za-z0-9])"
_SECRET_JWT_PATTERN = re.compile(
    rf'''({_SECRET_JWT_PREFIX_BOUNDARY})eyJ[A-Za-z0-9_-]{{10,}}(?:\.|%(?:25)?2[eE]|\\{{1,2}}u002[eE])(?:[A-Za-z0-9_-]*(?:\.|%(?:25)?2[eE]|\\{{1,2}}u002[eE])[A-Za-z0-9_-]*(?:\.|%(?:25)?2[eE]|\\{{1,2}}u002[eE])[A-Za-z0-9_-]{{8,}}(?:\.|%(?:25)?2[eE]|\\{{1,2}}u002[eE])[A-Za-z0-9_-]{{8,}}|(?:e30[A-Za-z0-9_-]*|e[yw][A-Za-z0-9_-]{{5,}})(?:\.|%(?:25)?2[eE]|\\{{1,2}}u002[eE])[A-Za-z0-9_-]*)'''
)
_SECRET_BARE_BEARER_PATTERN = re.compile(
    rf'''(?i)({_SECRET_PREFIX_BOUNDARY}Bearer(?:(?:[ \t\f\x0b]*[:=]|(?:%(?:25)?(?:20|09))*%(?:25)?3[aAdD])(?:[ \t\f\x0b]|%(?:25)?(?:20|09|2[bB])|\+)*|[ \t\f\x0b]+|%(?:25)?(?:20|09|2[bB])|\+))(?:[A-Za-z0-9._~+/=-]+:[A-Za-z0-9._~+/=:-]{{4,}}[A-Za-z0-9._~+/=-](?:%[0-9A-Fa-f]{{2}}[A-Za-z0-9._~+/=%:-]*)?|[A-Za-z0-9._~+/=-]{{12,}}(?:%[0-9A-Fa-f]{{2}}[A-Za-z0-9._~+/=%-]*)?|(?:[A-Za-z._~+/=-]{{4,}}[0-9][A-Za-z0-9._~+/=-]*|[A-Za-z._~+/=-]{{3}}[0-9][A-Za-z0-9._~+/=-]{{2,}}|[A-Za-z._~+/=-]{{2}}[0-9][A-Za-z0-9._~+/=-]{{3,}}|[A-Za-z._~+/=-][0-9][A-Za-z0-9._~+/=-]{{4,}}|[0-9][A-Za-z0-9._~+/=-]{{5,}})(?:%[0-9A-Fa-f]{{2}}[A-Za-z0-9._~+/=%-]*)?|[A-Za-z0-9._~+/=-]*%[0-9A-Fa-f]{{2}}[A-Za-z0-9._~+/=%-]{{6,}})'''
)
_SECRET_BARE_SESSION_KEY_PATTERN = re.compile(
    rf'''(?i)({_SECRET_PREFIX_BOUNDARY}(?:passport[_:-]?session(?:[_:-]|%(?:25)?3[aA])|session(?::|%(?:25)?3[aA])))[A-Za-z0-9._:-]{{8,}}'''
)

_SECRET_RULES: tuple[tuple[re.Pattern[str], str, str], ...] = (
    (_SECRET_PEM_KEY_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_PEM_UNCLOSED_KEY_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_URL_USERINFO_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_ENCODED_URL_USERINFO_SINGLE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_ENCODED_URL_USERINFO_DOUBLE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_QUOTED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_UNICODE_QUOTED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_TRIPLE_ESCAPED_QUOTED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_ESCAPED_QUOTED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_TRIPLE_ESCAPED_SINGLE_QUOTED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_ESCAPED_SINGLE_QUOTED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_PLAIN_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_NESTED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_DOUBLE_ENC_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_SINGLE_ENC_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_UNCLOSED_NESTED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_UNCLOSED_LIST_VALUE_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_STRUCTURED_AUTH_PATTERN, r"\1***", "${1}***"),
    (_SECRET_DEEP_ESCAPED_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_TRIPLE_ESCAPED_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_MULTI_ESCAPED_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_ESCAPED_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_MULTI_COOKIE_PATTERN, r"\1***", "${1}***"),
    (_SECRET_DOUBLE_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_DEEP_ESCAPED_SINGLE_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_TRIPLE_ESCAPED_SINGLE_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_MULTI_ESCAPED_SINGLE_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_ESCAPED_SINGLE_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_SINGLE_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_UNICODE_QUOTED_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_DOUBLE_ENC_DOUBLE_QUOTED_KV_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_DOUBLE_ENC_SINGLE_QUOTED_KV_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_SINGLE_ENC_DOUBLE_QUOTED_KV_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_SINGLE_ENC_SINGLE_QUOTED_KV_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_JSON_OBJ_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_KV_PATTERN, r"\1***", "${1}***"),
    (_SECRET_GENERIC_AUTH_TAIL_PATTERN, r"\1***\2", "${1}***${2}"),
    (_SECRET_BRACKET_PATTERN, r"\1***", "${1}***"),
    (_SECRET_JWT_PATTERN, r"\1***", "${1}***"),
    (_SECRET_BARE_BEARER_PATTERN, r"\1***", "${1}***"),
    (_SECRET_BARE_SESSION_KEY_PATTERN, r"\1***", "${1}***"),
)

_AUTH_HEADER_SCHEMES = r"(?i:Bearer|Basic|Digest|Token|Api[-_]?Key|JWT|Negotiate|NTLM|OAuth|MAC|Hawk|Bot|SharedAccessSignature|AWS4-HMAC-SHA256(?:-[A-Z0-9-]+)?|WECHATPAY2-[A-Z0-9-]+)"
_FORBIDDEN_AUTH_HEADER_NAMES = frozenset(
    {
        "host",
        "content-length",
        "transfer-encoding",
        "connection",
        "accept-encoding",
        "accept",
        "upgrade",
        "te",
        "trailer",
        "keep-alive",
        "proxy-authorization",
    }
)

_RE2_META_PATTERN = re.compile(r"([\\.+\*?()|\[\]{}^$])")
_LOGSQL_CTRL_CHARS_PATTERN = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\x85\u2028\u2029]")
_MAX_STACK_CHARS = 1500
_MAX_MSG_CHARS = 1000
_MAX_SAMPLE_MSG_CHARS = 400
_MAX_RESPONSE_BYTES = 16 * 1024 * 1024
_READ_CHUNK_BYTES = 65536


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    """禁止内部 VictoriaLogs API 自动跟随 HTTP 重定向，防止跨源泄露 Authorization/自定义鉴权头。"""

    def redirect_request(self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> Any:
        safe_target = mask_sensitive(newurl)
        raise urllib.error.HTTPError(
            req.full_url,
            code,
            f"已禁止自动重定向（防止鉴权头泄露）-> {safe_target}",
            headers,
            fp,
        )


def _reject_json_constant(token: str) -> Any:
    raise ValueError(f"非标准 JSON 常量: {token}")


def _validate_and_split_url(base_url: str) -> str:
    """校验 LOG_BACKEND_URL 仅允许 http/https，禁止内联 userinfo/query/fragment/path 参数/路径穿越/非法端口/控制符。"""
    src = base_url or ""
    if "\r" in src or "\n" in src:
        raise ValueError("非法 LOG_BACKEND_URL：不允许包含换行符 CR/LF")
    raw = src.strip(" \t")
    if not raw or any(ord(c) < 0x20 or ord(c) == 0x7F or c.isspace() for c in raw):
        raise ValueError("非法 LOG_BACKEND_URL：不能为空或包含空白/控制字符")
    try:
        parsed = urllib.parse.urlsplit(raw)
    except ValueError as exc:
        raise ValueError("非法 LOG_BACKEND_URL：URL 语法或 IPv6 主机格式无效") from exc
    if parsed.scheme.lower() not in ("http", "https"):
        raise ValueError(f"非法 LOG_BACKEND_URL 协议: {parsed.scheme!r}，仅允许 http / https")
    if not parsed.hostname:
        raise ValueError("非法 LOG_BACKEND_URL：缺少合法主机名")
    if parsed.netloc.endswith(":"):
        raise ValueError("非法 LOG_BACKEND_URL：URL 末尾不能包含空端口冒号 ':'")
    try:
        port = parsed.port
    except ValueError as exc:
        raise ValueError("非法 LOG_BACKEND_URL：端口号格式非法或越界") from exc
    if port is not None and not (1 <= port <= 65535):
        raise ValueError(f"非法 LOG_BACKEND_URL：端口号越界 ({port})")
    if parsed.username is not None or parsed.password is not None:
        raise ValueError("非法 LOG_BACKEND_URL：禁止在 URL 中内联账号密码，请改用 LOG_AUTH_USER / LOG_AUTH_PASS")
    if parsed.query or parsed.fragment or "?" in raw or "#" in raw:
        raise ValueError("非法 LOG_BACKEND_URL：不允许包含 query 参数或 fragment")
    if ";" in parsed.path or "\\" in parsed.path:
        raise ValueError("非法 LOG_BACKEND_URL：路径不允许包含 ';' 或 '\\'")
    decoded_path = parsed.path
    for _ in range(5):
        nxt = urllib.parse.unquote(decoded_path)
        if nxt == decoded_path:
            break
        decoded_path = nxt
    else:
        if urllib.parse.unquote(decoded_path) != decoded_path:
            raise ValueError("非法 LOG_BACKEND_URL：路径包含过深嵌套百分号编码")
    if "\\" in decoded_path or ";" in decoded_path or "?" in decoded_path or "#" in decoded_path:
        raise ValueError("非法 LOG_BACKEND_URL：解码后路径不允许包含 '\\'、';'、'?' 或 '#'")
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in decoded_path):
        raise ValueError("非法 LOG_BACKEND_URL：解码后路径不允许包含控制字符")
    decoded_segments = decoded_path.split("/")
    if "." in decoded_segments or ".." in decoded_segments:
        raise ValueError("非法 LOG_BACKEND_URL：路径不允许包含 '.' 或 '..' 穿越段")
    for raw_seg in parsed.path.split("/"):
        if "%" in raw_seg:
            dec_seg = raw_seg
            for _ in range(5):
                nxt_seg = urllib.parse.unquote(dec_seg)
                if nxt_seg == dec_seg:
                    break
                dec_seg = nxt_seg
            if dec_seg == "." or ".." in dec_seg:
                raise ValueError("非法 LOG_BACKEND_URL：路径不允许包含百分号编码的 '.' 或 '..'")
    return raw.rstrip("/")


def escape_re2_literal(value: str) -> str:
    """将输入按 RE2 字面量规则转义（等价 Go regexp.QuoteMeta），避免 $ / [] / () 破坏 LogsQL 正则。"""
    return _RE2_META_PATTERN.sub(r"\\\1", value)


def quote_logsql(value: str) -> str:
    """将用户输入安全转义为 LogsQL 双引号字面量，防止查询语法注入与控制字符污染。"""
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", " ")
        .replace("\r", " ")
    )
    escaped = _LOGSQL_CTRL_CHARS_PATTERN.sub(" ", escaped)
    return f'"{escaped}"'


def _may_contain_sensitive_data(text: str) -> bool:
    """快速预过滤（与 Java LogContext.mayContainSensitiveData 口径对齐），跳过明显无凭据的长日志正则扫描。"""
    if "eyJ" in text:
        return True
    low = text.casefold()
    if "-----begin" in low or "bearer" in low or "sess" in low or "\\u003" in low or "\\u0040" in low:
        return True
    has_kv = (":" in low) or ("=" in low) or ("[" in low)
    has_pct = "%" in low
    if has_pct:
        has_kv = True
    has_at = "@" in low
    if has_at and (
        ":/" in low
        or ":\\" in low
        or (
            has_pct
            and (
                ":%2f" in low
                or ":%252f" in low
                or "%3a/" in low
                or "%3a\\" in low
                or "%3a%2f" in low
                or "%3a%252f" in low
                or "%253a/" in low
                or "%253a\\" in low
                or "%253a%2f" in low
                or "%253a%252f" in low
            )
        )
    ):
        return True
    if has_pct and ("%40" in low or "%2540" in low):
        return True
    if not has_kv:
        return False
    return any(
        kw in low
        for kw in (
            "pass",
            "pwd",
            "jwt",
            "tok",
            "sec",
            "key",
            "sig",
            "code",
            "tick",
            "rece",
            "cred",
            "auth",
            "cook",
        )
    )


def _last_unquoted_close_bracket_end(line: str) -> int:
    """返回单行中最后一个位于引号外的 ']' 之后的索引（无引号外 ']' 返回 0）。"""
    if "]" not in line:
        return 0
    quote = ""
    esc_quote = False
    last_end = 0
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if quote:
            if ch == "\\":
                if esc_quote and i + 1 < n and line[i + 1] == quote:
                    quote = ""
                    esc_quote = False
                    i += 2
                    continue
                i += 2
                continue
            if not esc_quote and ch == quote:
                quote = ""
            i += 1
            continue
        if ch == "\\" and i + 1 < n and line[i + 1] in ('"', "'"):
            quote = line[i + 1]
            esc_quote = True
            i += 2
            continue
        if ch in ('"', "'"):
            quote = ch
            esc_quote = False
        elif ch == "]":
            last_end = i + 1
        i += 1
    return last_end


def _unclosed_list_close_end(line: str) -> int:
    """返回单行中最后一个引号外 ']' / '%5d' / '%255d' 之后的索引（无闭合符返回 0）。"""
    close_end = _last_unquoted_close_bracket_end(line)
    if "%" in line:
        low = line.lower()
        p5 = low.rfind("%5d")
        if p5 >= 0 and p5 + 3 > close_end:
            close_end = p5 + 3
        p255 = low.rfind("%255d")
        if p255 >= 0 and p255 + 5 > close_end:
            close_end = p255 + 5
    return close_end


def _tail_has_list_open(tail: str) -> bool:
    if "[" in tail:
        return True
    if "%" in tail:
        low_tail = tail.lower()
        if "%5b" in low_tail or "%255b" in low_tail:
            return True
    return False


def _line_can_continue_unclosed_list(line: str) -> bool:
    stripped = line.rstrip(" \t\r")
    if not stripped:
        return False
    if stripped.endswith((",", "[")):
        return True
    low = stripped.lower()
    return low.endswith(("%5b", "%255b"))


def _apply_unclosed_list_rule(text: str) -> str:
    """按行/多行续行块局部执行未闭合列表规则，并对闭合符前的长前缀做 160 字符窗口截断，彻底消除跨行与同行 '][' 的 O(n²) 回溯。"""
    if "[" not in text and "%" not in text:
        return text
    lines = text.split("\n")
    out: list[str] = []
    n = len(lines)
    i = 0
    changed = False
    while i < n:
        line = lines[i]
        close_end = _unclosed_list_close_end(line)
        tail = line[close_end:]
        if not _tail_has_list_open(tail):
            out.append(line)
            i += 1
            continue
        win_start = max(0, close_end - 160) if close_end > 0 else 0
        j = i
        if _line_can_continue_unclosed_list(line):
            steps = 0
            while j + 1 < n and steps < 33:
                nxt = lines[j + 1]
                if _last_unquoted_close_bracket_end(nxt) > 0:
                    break
                j += 1
                steps += 1
                if not nxt.rstrip(" \t\r").endswith(","):
                    break
        prefix = line[:win_start]
        last_line = lines[j]
        trailing_cr = "\r" if last_line.endswith("\r") else ""
        if j == i:
            block = line[win_start : len(line) - len(trailing_cr)]
        else:
            last_body = last_line[:-1] if trailing_cr else last_line
            block = "\n".join([line[win_start:], *lines[i + 1 : j], last_body])
        replaced = _SECRET_UNCLOSED_LIST_VALUE_PATTERN.sub(r"\1***\2", block)
        if replaced != block:
            changed = True
        out.append(prefix + replaced + trailing_cr)
        i = j + 1
    return "\n".join(out) if changed else text


def _apply_unclosed_nested_list_rule(text: str) -> str:
    """仅当文本包含列表起始符时执行未闭合嵌套/含引号']'列表规则（线性时间，覆盖单/多元素闭合内层数组、尾逗号与跨行嵌套）。"""
    if "[" not in text and "%" not in text:
        return text
    return _SECRET_UNCLOSED_NESTED_LIST_VALUE_PATTERN.sub(r"\1***\2", text)


def mask_sensitive(text: str) -> str:
    """对常见凭据字段（PEM/URL userinfo/引号/多值 Cookie/KV/方括号/JWT/Bearer/Redis session）做只读返回前脱敏。"""
    if not text or not _may_contain_sensitive_data(text):
        return text
    masked = text
    for pattern, repl, _ in _SECRET_RULES:
        if pattern is _SECRET_PEM_KEY_PATTERN and "-----end" not in masked.lower():
            continue
        if pattern is _SECRET_UNCLOSED_LIST_VALUE_PATTERN:
            masked = _apply_unclosed_list_rule(masked)
            continue
        if pattern is _SECRET_UNCLOSED_NESTED_LIST_VALUE_PATTERN:
            masked = _apply_unclosed_nested_list_rule(masked)
            continue
        masked = pattern.sub(repl, masked)
    return masked


def _normalize_entry(raw: dict[str, Any]) -> dict[str, Any]:
    """裁剪并规范化单条日志，防止超长堆栈或冗余内部字段撑爆 AI 上下文。"""
    entry: dict[str, Any] = {}
    for key in (
        "_time",
        "ts",
        "env",
        "service",
        "node_id",
        "server_id",
        "level",
        "logger",
        "thread",
        "log_type",
        "event",
        "player_id",
        "account_id",
        "trace_id",
        "msg_id",
        "msg_name",
        "err_class",
    ):
        val = raw.get(key)
        if val is not None and val != "":
            if key in ("logger", "thread", "event", "msg_name", "trace_id", "err_class") or isinstance(val, (dict, list)):
                s_val = mask_sensitive(str(val))
                if len(s_val) > 512:
                    s_val = s_val[:512] + "...(truncated)"
                entry[key] = s_val
            else:
                entry[key] = val

    msg = raw.get("_msg")
    if msg is None:
        msg = raw.get("msg", "")
    msg_str = mask_sensitive(str(msg))
    if len(msg_str) > _MAX_MSG_CHARS:
        msg_str = msg_str[:_MAX_MSG_CHARS] + "...(truncated)"
    entry["msg"] = msg_str

    stack = raw.get("stack")
    if stack:
        stack_str = mask_sensitive(str(stack))
        if len(stack_str) > _MAX_STACK_CHARS:
            stack_str = stack_str[:_MAX_STACK_CHARS] + "\n...(truncated)"
        entry["stack"] = stack_str
    return entry


class VictoriaLogsBackend(LogBackend):
    """基于 VictoriaLogs HTTP API (/select/logsql/query) 的只读查询实现。"""

    def __init__(
        self,
        base_url: str,
        default_env: str | None = None,
        auth_header: str | None = None,
        timeout_sec: int = 15,
        allow_env_proxy: bool = False,
    ) -> None:
        self.base_url = _validate_and_split_url(base_url)
        self._display_url = self.base_url
        self.default_env = self._norm_opt_str(default_env, "LOG_DEFAULT_ENV")
        if isinstance(timeout_sec, bool) or not isinstance(timeout_sec, int) or not (1 <= timeout_sec <= 300):
            raise ValueError(f"非法 timeout_sec={timeout_sec!r}，必须是 1..300 之间的整数")
        if auth_header is not None and any(ord(c) < 0x20 or ord(c) > 0x7E for c in auth_header):
            raise ValueError("非法 LOG_AUTH_HEADER：仅允许可见 ASCII 字符，禁止控制字符或非 ASCII 字符")
        self.auth_header = auth_header.strip() if auth_header else None
        if self.auth_header:
            if self.auth_header.startswith(":"):
                raise ValueError("非法 LOG_AUTH_HEADER：不能以冒号 ':' 开头（缺少 Header 名称或 Token）")
            # 拦截无凭据的空方案头（如 "Authorization: Bearer"、"Bearer"、"X-Api-Key:"）
            if (
                re.match(rf"^(?i:Authorization)\s*:\s*(?:{_AUTH_HEADER_SCHEMES}\s*)?$", self.auth_header)
                or re.match(rf"^{_AUTH_HEADER_SCHEMES}$", self.auth_header)
                or re.match(r"^[A-Za-z0-9_-]+:\s*$", self.auth_header)
            ):
                raise ValueError("非法 LOG_AUTH_HEADER：鉴权方案后缺少有效凭据")
            # 拦截 RFC 7230 禁止的 Header 名与冒号间空白（如 "Authorization : Bearer xxx"），防止静默回退为 Bearer
            if re.match(r"^[A-Za-z0-9_-]+[ \t]+:", self.auth_header):
                raise ValueError("非法 LOG_AUTH_HEADER：Header 名称与冒号 ':' 之间禁止包含空白字符")
            # 拦截无空格变体的受保护 HTTP 协议头（如 "Proxy-Authorization:Bearer ..."、"Host:evil.com"），防止静默回落为 Authorization: Bearer
            m_nospace_hdr = re.match(r"^([A-Za-z0-9_-]+):", self.auth_header)
            if m_nospace_hdr and m_nospace_hdr.group(1).lower() in _FORBIDDEN_AUTH_HEADER_NAMES:
                raise ValueError(f"非法 LOG_AUTH_HEADER：禁止覆盖受保护 HTTP 协议头 ({m_nospace_hdr.group(1).lower()})")
            if re.match(r"^[A-Za-z0-9_-]+:\s+\S", self.auth_header):
                hdr_name = self.auth_header.split(":", 1)[0].strip().lower()
                if hdr_name in _FORBIDDEN_AUTH_HEADER_NAMES:
                    raise ValueError(f"非法 LOG_AUTH_HEADER：禁止覆盖受保护 HTTP 协议头 ({hdr_name})")
            elif re.match(r"^(?i:Authorization):\S", self.auth_header) and not re.match(
                rf"^(?i:Authorization):\s*{_AUTH_HEADER_SCHEMES}\s+\S", self.auth_header
            ):
                raise ValueError("非法 LOG_AUTH_HEADER：无法识别的 Authorization 无空格格式（请在冒号后加空格或使用已知 Scheme）")
        self.timeout_sec = timeout_sec
        self.allow_env_proxy = bool(allow_env_proxy)
        if self.allow_env_proxy:
            self._opener = urllib.request.build_opener(_NoRedirectHandler())
        else:
            # 默认禁用宿主机 HTTP_PROXY/HTTPS_PROXY 环境变量，防止将带 Authorization 头的内网日志请求转发至外部代理
            self._opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirectHandler())

    def _headers(self) -> dict[str, str]:
        headers = {
            "Accept": "application/json",
            "Accept-Encoding": "gzip, identity",
        }
        if self.auth_header:
            # 自定义 HTTP Header 须写成 "Header-Name: value"（冒号后带空白），
            # 以便将无空格的裸 Token（如 "key_id:secret"）安全回落为 Authorization: Bearer；
            # 同时对无歧义的 "Authorization:<Scheme> ..."（含无空格写法）识别为 Authorization 头。
            if re.match(r"^[A-Za-z0-9_-]+:\s+\S", self.auth_header):
                k, v = self.auth_header.split(":", 1)
                headers[k.strip()] = v.strip()
            elif re.match(rf"^(?i:Authorization):\s*{_AUTH_HEADER_SCHEMES}\s+\S", self.auth_header):
                _, v = self.auth_header.split(":", 1)
                headers["Authorization"] = v.strip()
            elif re.match(rf"^{_AUTH_HEADER_SCHEMES}\s+\S", self.auth_header):
                headers["Authorization"] = self.auth_header
            else:
                headers["Authorization"] = f"Bearer {self.auth_header}"
        return headers

    def _read_bounded_response(self, resp: Any, deadline: float | None = None) -> str:
        """按字节上限与墙钟超时流式读取 HTTP 响应体，支持流式增量 gzip 解压，防止超大载荷或慢速滴水撑爆 MCP 进程。"""
        limit = _MAX_RESPONSE_BYTES
        encoding = (resp.headers.get("Content-Encoding") or "").lower()
        is_gzip = "gzip" in encoding
        raw_total = 0

        if not is_gzip:
            chunks: list[bytes] = []
            while True:
                if deadline is not None and time.monotonic() > deadline:
                    raise RuntimeError(f"VictoriaLogs 响应读取超时（超过 {self.timeout_sec}s 总时限）")
                to_read = min(_READ_CHUNK_BYTES, limit + 1 - raw_total)
                chunk = resp.read(to_read)
                if not chunk:
                    break
                raw_total += len(chunk)
                if raw_total > limit:
                    raise RuntimeError(f"VictoriaLogs 响应体超过上限 ({limit} bytes)，请缩小时间窗或降低 limit")
                chunks.append(chunk)
            return b"".join(chunks).decode("utf-8", errors="replace")

        decoded_chunks: list[bytes] = []
        decoded_total = 0
        decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
        saw_any_bytes = False
        try:
            while True:
                if deadline is not None and time.monotonic() > deadline:
                    raise RuntimeError(f"VictoriaLogs 响应读取超时（超过 {self.timeout_sec}s 总时限）")
                chunk = resp.read(min(_READ_CHUNK_BYTES, limit + 1 - raw_total))
                if not chunk:
                    break
                saw_any_bytes = True
                raw_total += len(chunk)
                if raw_total > limit:
                    raise RuntimeError(f"VictoriaLogs 响应体超过上限 ({limit} bytes)，请缩小时间窗或降低 limit")

                pending = chunk
                while pending:
                    remaining_out = limit + 1 - decoded_total
                    out = decomp.decompress(pending, remaining_out)
                    if out:
                        decoded_total += len(out)
                        if decoded_total > limit:
                            raise RuntimeError(f"VictoriaLogs 解压后响应体超过上限 ({limit} bytes)，请缩小时间窗或降低 limit")
                        decoded_chunks.append(out)
                    if decomp.unconsumed_tail:
                        if decoded_total >= limit:
                            raise RuntimeError(f"VictoriaLogs 解压后响应体超过上限 ({limit} bytes)，请缩小时间窗或降低 limit")
                        pending = decomp.unconsumed_tail
                    elif decomp.eof:
                        unused = decomp.unused_data
                        if unused:
                            decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
                            pending = unused
                        else:
                            pending = b""
                    else:
                        pending = b""

            if saw_any_bytes:
                tail = decomp.flush(limit + 1 - decoded_total)
                if tail:
                    decoded_total += len(tail)
                    if decoded_total > limit:
                        raise RuntimeError(f"VictoriaLogs 解压后响应体超过上限 ({limit} bytes)，请缩小时间窗或降低 limit")
                    decoded_chunks.append(tail)
                if not decomp.eof:
                    raise EOFError("truncated gzip stream")
        except (RuntimeError, TimeoutError):
            raise
        except (gzip.BadGzipFile, EOFError, OSError, zlib.error) as exc:
            raise RuntimeError(f"VictoriaLogs gzip 响应解压失败: {exc}") from exc

        return b"".join(decoded_chunks).decode("utf-8", errors="replace")

    _MAX_GET_URL_BYTES = 8192

    def _http_get(self, path: str, params: dict[str, Any] | None = None) -> str:
        url = f"{self.base_url}{path}"
        if params:
            filtered = {k: v for k, v in params.items() if v is not None and v != ""}
            if filtered:
                try:
                    url = f"{url}?{urllib.parse.urlencode(filtered)}"
                except UnicodeEncodeError as exc:
                    raise ValueError("VictoriaLogs GET 查询参数包含非法 Unicode 代理项字符") from exc
        try:
            url_bytes_len = len(url.encode("utf-8"))
        except UnicodeEncodeError as exc:
            raise ValueError("VictoriaLogs GET URL 包含非法 Unicode 代理项字符") from exc
        if url_bytes_len > self._MAX_GET_URL_BYTES:
            raise ValueError(
                f"VictoriaLogs GET 查询 URL 长度超过上限 ({self._MAX_GET_URL_BYTES} bytes)，请缩短关键词或减少过滤条件"
            )
        req = urllib.request.Request(url, headers=self._headers(), method="GET")
        deadline = time.monotonic() + max(1, self.timeout_sec)
        try:
            with self._opener.open(req, timeout=self.timeout_sec) as resp:
                return self._read_bounded_response(resp, deadline=deadline)
        except urllib.error.HTTPError as exc:
            with exc:
                err_chunks: list[bytes] = []
                err_read = 0
                if exc.fp is not None:
                    while err_read < 65536:
                        if time.monotonic() > deadline:
                            break
                        chunk = exc.read(min(4096, 65536 - err_read))
                        if not chunk:
                            break
                        err_chunks.append(chunk)
                        err_read += len(chunk)
                raw_err = b"".join(err_chunks)
                encoding = (exc.headers.get("Content-Encoding") or "").lower() if exc.headers else ""
                if "gzip" in encoding and raw_err:
                    try:
                        dobj = zlib.decompressobj(16 + zlib.MAX_WBITS)
                        partial = dobj.decompress(raw_err, 4096)
                        if partial:
                            raw_err = partial
                        elif dobj.eof:
                            raw_err = b""
                        else:
                            raw_err = b"<truncated-gzip-error-body>"
                    except zlib.error:
                        raw_err = b"<invalid-gzip-error-body>"
                raw_text = raw_err.decode("utf-8", errors="replace")[:4096]
                if not raw_text and exc.reason:
                    raw_text = str(exc.reason)
                body = mask_sensitive(raw_text)[:400]
            raise RuntimeError(f"VictoriaLogs HTTP {exc.code}: {body}") from exc
        except urllib.error.URLError as exc:
            safe_reason = mask_sensitive(str(exc.reason))
            raise RuntimeError(f"VictoriaLogs 连接失败 ({self._display_url}): {safe_reason}") from exc
        except TimeoutError as exc:
            safe_reason = mask_sensitive(str(exc)) or f"超过 {self.timeout_sec}s"
            raise RuntimeError(f"VictoriaLogs 请求超时 ({self._display_url}): {safe_reason}") from exc
        except UnicodeEncodeError as exc:
            raise RuntimeError(f"VictoriaLogs 请求头编码失败 ({self._display_url}): 包含非法非 ASCII/Latin-1 字符") from None
        except (http.client.HTTPException, OSError) as exc:
            safe_reason = mask_sensitive(str(exc))
            raise RuntimeError(f"VictoriaLogs 通信异常 ({self._display_url}): {safe_reason}") from exc

    def _query_ndjson(
        self,
        query: str,
        start_time: str | None = None,
        end_time: str | None = None,
        limit: int = 100,
    ) -> list[dict[str, Any]]:
        body = self._http_get(
            "/select/logsql/query",
            {
                "query": query,
                "start": start_time,
                "end": end_time,
                "limit": max(1, min(limit, 501)),
            },
        )
        items: list[dict[str, Any]] = []
        # 严禁使用 str.splitlines()，避免 U+2028/U+2029/NEL 等 Unicode 分隔符把单条合法 JSON 拦腰截断
        for idx, raw_line in enumerate(body.split("\n"), start=1):
            line = raw_line.rstrip("\r").strip()
            if not line:
                continue
            try:
                parsed = json.loads(line, parse_constant=_reject_json_constant)
            except (json.JSONDecodeError, RecursionError, ValueError) as exc:
                sample = mask_sensitive(line[:4096])[:160]
                raise RuntimeError(
                    f"VictoriaLogs 返回非 JSON 响应（第 {idx} 行解析失败，疑似网关/SSO 拦截或响应截断）: {sample}"
                ) from exc
            if not isinstance(parsed, dict):
                sample = mask_sensitive(line[:4096])[:160]
                raise RuntimeError(
                    f"VictoriaLogs 返回非法 NDJSON 结构（第 {idx} 行预期对象，收到 {type(parsed).__name__}）: {sample}"
                )
            items.append(parsed)
        return items

    _MAX_QUERY_PARAM_CHARS = 1024

    def _norm_opt_str(self, value: Any, field_name: str) -> str | None:
        if value is None:
            return None
        if isinstance(value, (bool, float, list, dict)):
            raise ValueError(f"非法 {field_name} 参数: 必须为标量字符串，收到 {type(value).__name__}")
        text = str(value).strip()
        if len(text) > self._MAX_QUERY_PARAM_CHARS:
            raise ValueError(f"非法 {field_name} 参数: 长度超过上限 ({self._MAX_QUERY_PARAM_CHARS} 字符)")
        if any(0xD800 <= ord(c) <= 0xDFFF for c in text):
            raise ValueError(f"非法 {field_name} 参数: 包含孤立 UTF-16 代理项字符")
        return text or None

    def _env_filter(self, env: str | None) -> str | None:
        norm_env = self._norm_opt_str(env, "env")
        effective = norm_env if norm_env else self.default_env
        return f"env:={quote_logsql(effective)}" if effective else None

    def health(
        self,
        env: str | None = None,
        start_time: str | None = None,
        end_time: str | None = None,
    ) -> dict[str, Any]:
        health_text = self._http_get("/health").strip()
        if not start_time or not end_time:
            now = datetime.now(timezone.utc)
            if end_time and not start_time:
                try:
                    raw_end = end_time.strip()
                    if raw_end.endswith(("Z", "z")):
                        raw_end = raw_end[:-1] + "+00:00"
                    anchor = datetime.fromisoformat(raw_end)
                    if anchor.tzinfo is None:
                        anchor = anchor.replace(tzinfo=timezone.utc)
                    else:
                        anchor = anchor.astimezone(timezone.utc)
                except ValueError:
                    anchor = now
                start_time = (anchor - timedelta(hours=24)).isoformat().replace("+00:00", "Z")
            else:
                end_time = end_time or now.isoformat().replace("+00:00", "Z")
                start_time = start_time or (now - timedelta(hours=24)).isoformat().replace("+00:00", "Z")
        filters = [self._env_filter(env)]
        base_q = " AND ".join(f for f in filters if f) or "*"
        max_streams = 100
        stats_q = (
            f"{base_q} | stats by (env, service, node_id, log_type) count() as cnt "
            f"| sort by (cnt) desc limit {max_streams + 1}"
        )
        rows = self._query_ndjson(stats_q, start_time=start_time, end_time=end_time, limit=max_streams + 1)
        truncated = len(rows) > max_streams
        if truncated:
            rows = rows[:max_streams]
        return {
            "backend": "victorialogs",
            "url": self._display_url,
            "status": health_text or "OK",
            "window": {"start": start_time, "end": end_time},
            "truncated": truncated,
            "streams": rows,
        }

    def _identity_clause(self, norm_player: str | None, norm_account: str | None) -> str:
        """构造玩家/账号过滤表达式；同时提供时用 OR 关联该账号下无 player_id 的登录服日志。"""
        if norm_player and norm_account:
            return f'(player_id:={quote_logsql(norm_player)} OR (account_id:={quote_logsql(norm_account)} AND player_id:=""))'
        if norm_player:
            return f"player_id:={quote_logsql(norm_player)}"
        return f"account_id:={quote_logsql(str(norm_account))}"

    @staticmethod
    def _clamp_int_limit(limit: Any, max_limit: int) -> int:
        if isinstance(limit, bool) or not isinstance(limit, int):
            raise ValueError(f"非法 limit 参数: 必须为正整数，收到 {type(limit).__name__} ({limit!r})")
        if limit < 1:
            raise ValueError(f"非法 limit 参数: 必须 >= 1，收到 {limit}")
        return min(limit, max_limit)

    def get_player_timeline(
        self,
        player_id: str | None = None,
        start_time: str = "",
        end_time: str = "",
        env: str | None = None,
        include_bi: bool = False,
        levels: list[str] | None = None,
        limit: int = 100,
        account_id: str | None = None,
        order: str = "latest",
    ) -> dict[str, Any]:
        norm_player = self._norm_opt_str(player_id, "player_id")
        norm_account = self._norm_opt_str(account_id, "account_id")
        if not norm_player and not norm_account:
            raise ValueError("get_player_timeline 至少需要提供 player_id 或 account_id 之一")
        effective_order = (order or "latest").strip().lower()
        if effective_order not in ("latest", "asc", "desc"):
            raise ValueError(f"非法 order 参数: {order!r}，允许值为 latest / asc / desc")

        safe_limit = self._clamp_int_limit(limit, 500)
        clauses: list[str] = [self._identity_clause(norm_player, norm_account)]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        if not include_bi:
            clauses.append('log_type:="app"')
        if levels is not None:
            if not isinstance(levels, list):
                raise ValueError(f"非法 levels 参数: 必须为字符串数组，收到 {type(levels).__name__}")
            if len(levels) > 16:
                raise ValueError(f"非法 levels 参数: 最多支持 16 个级别，收到 {len(levels)} 个")
            valid_levels: list[str] = []
            for idx, lv in enumerate(levels):
                if not isinstance(lv, str) or not lv.strip():
                    raise ValueError(f"非法 levels[{idx}] 参数: 必须为非空字符串，收到 {lv!r}")
                lv_norm = lv.strip().upper()
                if len(lv_norm) > 32:
                    raise ValueError(f"非法 levels[{idx}] 参数: 长度超过上限 (32 字符)")
                valid_levels.append(quote_logsql(lv_norm))
            if len(valid_levels) == 1:
                level_expr = f"level:={valid_levels[0]}"
            elif valid_levels:
                level_expr = f"({' OR '.join(f'level:={lv}' for lv in valid_levels)})"
            else:
                level_expr = ""
            if level_expr:
                if include_bi:
                    clauses.append(f'(log_type:="bi" OR {level_expr})')
                else:
                    clauses.append(level_expr)
        sort_dir = "asc" if effective_order == "asc" else "desc"
        query = f"{' AND '.join(clauses)} | sort by (_time) {sort_dir} limit {safe_limit + 1}"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit + 1)
        truncated = len(raw_rows) > safe_limit
        if truncated:
            raw_rows = raw_rows[:safe_limit]
        if effective_order == "latest":
            raw_rows.reverse()
        entries = [_normalize_entry(r) for r in raw_rows]
        result: dict[str, Any] = {
            "query": query,
            "window": {"start": start_time, "end": end_time},
            "order": effective_order,
            "count": len(entries),
            "truncated": truncated,
            "entries": entries,
        }
        if norm_player:
            result["player_id"] = norm_player
        if norm_account:
            result["account_id"] = norm_account
        return result

    def get_trace_detail(
        self,
        trace_id: str,
        start_time: str | None = None,
        end_time: str | None = None,
        env: str | None = None,
        limit: int = 200,
    ) -> dict[str, Any]:
        norm_trace = self._norm_opt_str(trace_id, "trace_id")
        if not norm_trace:
            raise ValueError("get_trace_detail 必须提供非空的 trace_id")
        safe_limit = self._clamp_int_limit(limit, 500)
        clauses = [f"trace_id:={quote_logsql(norm_trace)}"]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        query = f"{' AND '.join(clauses)} | sort by (_time) asc limit {safe_limit + 1}"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit + 1)
        truncated = len(raw_rows) > safe_limit
        if truncated:
            raw_rows = raw_rows[:safe_limit]
        entries = [_normalize_entry(r) for r in raw_rows]
        return {
            "query": query,
            "window": {"start": start_time, "end": end_time},
            "trace_id": norm_trace,
            "count": len(entries),
            "truncated": truncated,
            "entries": entries,
        }

    def search_by_code_anchor(
        self,
        logger_or_class: str | None,
        keyword: str | None,
        start_time: str,
        end_time: str,
        env: str | None = None,
        level: str | None = None,
        server_id: str | None = None,
        node_id: str | None = None,
        search_stack: bool = True,
        limit: int = 100,
        match_mode: str = "auto",
    ) -> dict[str, Any]:
        norm_logger = self._norm_opt_str(logger_or_class, "logger_or_class")
        norm_keyword = self._norm_opt_str(keyword, "keyword")
        has_logger = bool(norm_logger)
        has_keyword = bool(norm_keyword)
        logger_or_class = norm_logger
        keyword = norm_keyword
        if not has_logger and not has_keyword:
            raise ValueError("search_by_code_anchor 至少需要提供 logger_or_class 或 keyword 之一")
        effective_mode = (match_mode or "auto").strip().lower()
        if effective_mode not in ("auto", "word", "substring"):
            raise ValueError(f"非法 match_mode 参数: {match_mode!r}，允许值为 auto / word / substring")
        safe_limit = self._clamp_int_limit(limit, 500)
        clauses: list[str] = ['log_type:="app"']
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        norm_level = self._norm_opt_str(level, "level")
        if norm_level:
            clauses.append(f"level:={quote_logsql(norm_level.upper())}")
        norm_server_id = self._norm_opt_str(server_id, "server_id")
        if norm_server_id:
            clauses.append(f"server_id:={quote_logsql(norm_server_id)}")
        norm_node_id = self._norm_opt_str(node_id, "node_id")
        if norm_node_id:
            clauses.append(f"node_id:={quote_logsql(norm_node_id)}")
        if has_logger:
            clauses.append(f"logger:~{quote_logsql(escape_re2_literal(str(logger_or_class).strip()))}")
        if has_keyword:
            kw_raw = str(keyword).strip()
            use_substring = effective_mode == "substring" or (effective_mode == "auto" and not kw_raw.isascii())
            if use_substring:
                op = ":~"
                kw_expr = quote_logsql(escape_re2_literal(kw_raw))
            else:
                op = ":"
                kw_expr = quote_logsql(kw_raw)
            if search_stack:
                or_clause = f"(_msg{op}{kw_expr} OR stack{op}{kw_expr} OR err_class{op}{kw_expr})"
                if len(urllib.parse.quote(or_clause, safe="").encode("ascii")) > self._MAX_GET_URL_BYTES - 512:
                    raise ValueError(
                        "keyword 经转义与 3 字段 OR 展开后超出 GET URL 字节上限，请缩短关键词或设置 search_stack=False"
                    )
                clauses.append(or_clause)
            else:
                single_clause = f"_msg{op}{kw_expr}"
                if len(urllib.parse.quote(single_clause, safe="").encode("ascii")) > self._MAX_GET_URL_BYTES - 512:
                    raise ValueError("keyword 经转义后超出 GET URL 字节上限，请缩短关键词")
                clauses.append(single_clause)
        query = f"{' AND '.join(clauses)} | sort by (_time) desc limit {safe_limit + 1}"
        raw_rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit + 1)
        truncated = len(raw_rows) > safe_limit
        if truncated:
            raw_rows = raw_rows[:safe_limit]
        entries = [_normalize_entry(r) for r in raw_rows]
        return {
            "query": query,
            "count": len(entries),
            "truncated": truncated,
            "entries": entries,
        }

    def aggregate_errors(
        self,
        start_time: str,
        end_time: str,
        env: str | None = None,
        node_id: str | None = None,
        server_id: str | None = None,
        limit: int = 30,
    ) -> dict[str, Any]:
        clauses = ['log_type:="app"', '(level:="FATAL" OR level:="ERROR" OR level:="WARN")']
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        norm_node_id = self._norm_opt_str(node_id, "node_id")
        if norm_node_id:
            clauses.append(f"node_id:={quote_logsql(norm_node_id)}")
        norm_server_id = self._norm_opt_str(server_id, "server_id")
        if norm_server_id:
            clauses.append(f"server_id:={quote_logsql(norm_server_id)}")
        safe_limit = self._clamp_int_limit(limit, 100)
        query = (
            f"{' AND '.join(clauses)} "
            f"| stats by (service, node_id, level, logger, err_class) "
            f"count() as cnt, max(_time) as last_seen, any(_msg) as sample_msg, any(trace_id) if (trace_id:*) as sample_trace_id "
            f"| sort by (cnt) desc limit {safe_limit + 1}"
        )
        rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=safe_limit + 1)
        truncated = len(rows) > safe_limit
        if truncated:
            rows = rows[:safe_limit]
        groups: list[dict[str, Any]] = []
        for row in rows:
            item: dict[str, Any] = {}
            for k in ("service", "node_id", "level", "cnt", "last_seen"):
                if k in row and row[k] is not None and row[k] != "":
                    v = row[k]
                    if isinstance(v, (dict, list)):
                        sv = mask_sensitive(str(v))
                        item[k] = sv[:512] + "...(truncated)" if len(sv) > 512 else sv
                    else:
                        item[k] = v
            for k in ("logger", "err_class", "sample_trace_id"):
                val = row.get(k)
                if val is not None and val != "":
                    sv = mask_sensitive(str(val))
                    item[k] = sv[:512] + "...(truncated)" if len(sv) > 512 else sv
            sample_msg = row.get("sample_msg")
            if sample_msg is not None and sample_msg != "":
                masked = mask_sensitive(str(sample_msg))
                if len(masked) > _MAX_SAMPLE_MSG_CHARS:
                    masked = masked[:_MAX_SAMPLE_MSG_CHARS] + "...(truncated)"
                item["sample_msg"] = masked
            groups.append(item)
        return {
            "query": query,
            "count": len(groups),
            "truncated": truncated,
            "groups": groups,
        }

    def locate_player_nodes(
        self,
        player_id: str | None = None,
        start_time: str = "",
        end_time: str = "",
        env: str | None = None,
        account_id: str | None = None,
    ) -> dict[str, Any]:
        norm_player = self._norm_opt_str(player_id, "player_id")
        norm_account = self._norm_opt_str(account_id, "account_id")
        if not norm_player and not norm_account:
            raise ValueError("locate_player_nodes 至少需要提供 player_id 或 account_id 之一")
        clauses: list[str] = [self._identity_clause(norm_player, norm_account)]
        env_clause = self._env_filter(env)
        if env_clause:
            clauses.append(env_clause)
        max_nodes = 100
        query = (
            f"{' AND '.join(clauses)} "
            f"| stats by (env, service, node_id, server_id, log_type) "
            f"count() as cnt, min(_time) as first_seen, max(_time) as last_seen "
            f"| sort by (last_seen) desc limit {max_nodes + 1}"
        )
        rows = self._query_ndjson(query, start_time=start_time, end_time=end_time, limit=max_nodes + 1)
        truncated = len(rows) > max_nodes
        if truncated:
            rows = rows[:max_nodes]
        safe_rows: list[dict[str, Any]] = []
        for row in rows:
            if not isinstance(row, dict):
                continue
            item: dict[str, Any] = {}
            for k in ("env", "service", "node_id", "server_id", "log_type", "first_seen", "last_seen"):
                if k in row and row[k] is not None:
                    item[k] = mask_sensitive(str(row[k]))[:256]
            if "cnt" in row and row["cnt"] is not None:
                item["cnt"] = row["cnt"]
            safe_rows.append(item)
        result: dict[str, Any] = {
            "query": query,
            "truncated": truncated,
            "nodes": safe_rows,
        }
        if norm_player:
            result["player_id"] = norm_player
        if norm_account:
            result["account_id"] = norm_account
        return result
