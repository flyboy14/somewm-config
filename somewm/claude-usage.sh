#!/bin/sh
# Token usage from Claude Code transcripts (~/.claude/projects/**/*.jsonl),
# for claude.lua. One message can be logged several times while it streams:
# the last entry per message id wins.
# Cost: rough USD at API list prices (cache writes split 5 min / 1 h, fast
# mode x2). Subscription plans don't bill per token: it's an equivalent value.
# Output (tab separated, counts = input output cache_write cache_read usd):
#   T <counts>             today (local midnight on)
#   H <counts>             last 5 hours
#   M <model> <counts>     today, per model
#   S <session id> <counts>  whole session, for sessions active today
midnight=$(date -d "$(date +%F) 00:00" +%s)
now=$(date +%s)
find "$HOME/.claude/projects" -name '*.jsonl' -newermt "@$midnight" -print0 2>/dev/null |
xargs -0 -r jq -r 'select(.type == "assistant" and .message.usage and .message.id)
    | .message.usage as $u
    | [.message.id, (.sessionId // "-"), (.message.model // "?"),
       (.timestamp | sub("\\.[0-9]+"; "") | fromdateiso8601),
       ($u.input_tokens // 0), ($u.output_tokens // 0),
       ($u.cache_creation_input_tokens // 0), ($u.cache_read_input_tokens // 0),
       ($u.cache_creation.ephemeral_1h_input_tokens // 0), ($u.speed // "standard")]
    | @tsv' 2>/dev/null |
awk -F'\t' -v mid="$midnight" -v h5="$((now - 5 * 3600))" '
    function price(m) {   # $/MTok: in out write5m write1h read
        if (m ~ /fable-5-2|mythos-5-2/) { P[0]=8;  P[1]=40; P[2]=10;    P[3]=16;  P[4]=0.20 }
        else if (m ~ /fable|mythos/)    { P[0]=10; P[1]=50; P[2]=12.5;  P[3]=20;  P[4]=0.25 }
        else if (m ~ /opus-5-5/)        { P[0]=4;  P[1]=20; P[2]=5;     P[3]=8;   P[4]=0.20 }
        else if (m ~ /opus/)            { P[0]=5;  P[1]=25; P[2]=6.25;  P[3]=10;  P[4]=0.50 }
        else if (m ~ /sonnet-5-5/)      { P[0]=2;  P[1]=10; P[2]=2.5;   P[3]=4;   P[4]=0.10 }
        else if (m ~ /sonnet-5/)        { P[0]=2;  P[1]=10; P[2]=2.5;   P[3]=4;   P[4]=0.20 }
        else if (m ~ /sonnet/)          { P[0]=3;  P[1]=15; P[2]=3.75;  P[3]=6;   P[4]=0.30 }
        else if (m ~ /haiku-5-5/)       { P[0]=0.1; P[1]=0.5; P[2]=0.125; P[3]=0.2; P[4]=0.01 }
        else if (m ~ /haiku/)           { P[0]=1;  P[1]=5;  P[2]=1.25;  P[3]=2;   P[4]=0.10 }
        else                            { P[0]=0;  P[1]=0;  P[2]=0;     P[3]=0;   P[4]=0 }
    }
    { row[$1] = $0 }
    END {
        for (id in row) {
            split(row[id], f, "\t")
            sid = f[2]; model = f[3]; ts = f[4]
            price(model)
            w1 = f[9] > f[7] ? f[7] : f[9]
            f[9] = (f[5] * P[0] + f[6] * P[1] + (f[7] - w1) * P[2] + w1 * P[3] + f[8] * P[4]) / 1e6
            if (f[10] == "fast") f[9] *= 2
            for (i = 0; i < 4; i++) S[sid, i] += f[5 + i]
            S[sid, 4] += f[9]
            sids[sid] = 1
            if (ts >= mid) {
                for (i = 0; i < 4; i++) { T[i] += f[5 + i]; M[model, i] += f[5 + i] }
                T[4] += f[9]; M[model, 4] += f[9]
                models[model] = 1
            }
            if (ts >= h5) { for (i = 0; i < 4; i++) H[i] += f[5 + i]; H[4] += f[9] }
        }
        printf "T\t%d\t%d\t%d\t%d\t%.4f\n", T[0], T[1], T[2], T[3], T[4]
        printf "H\t%d\t%d\t%d\t%d\t%.4f\n", H[0], H[1], H[2], H[3], H[4]
        for (m in models) if (m != "<synthetic>")
            printf "M\t%s\t%d\t%d\t%d\t%d\t%.4f\n", m, M[m,0], M[m,1], M[m,2], M[m,3], M[m,4]
        for (s in sids) printf "S\t%s\t%d\t%d\t%d\t%d\t%.4f\n", s, S[s,0], S[s,1], S[s,2], S[s,3], S[s,4]
    }'
