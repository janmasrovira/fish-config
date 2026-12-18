# Common fzf flags for the interactive pickers: start in nav mode (search
# disabled) with j/k movement, and bind Tab to toggle between nav and
# text-filter mode. $argv[1] is the picker label (e.g. "monitor"); the
# remaining args are the keys to unbind/rebind across the toggle ("j" "k",
# plus "space" for the multi-select audio picker).
function __record_screen_navargs
    set -l label $argv[1]
    set -l keys (string join ',' $argv[2..])
    set -l toggle "tab:transform:case \"\$FZF_PROMPT\" in *filter*) echo \"disable-search+rebind($keys)+clear-query+change-prompt($label nav> )\";; *) echo \"enable-search+unbind($keys)+change-prompt($label filter> )\";; esac"
    set -l args --reverse --disabled --prompt "$label nav> " --bind 'j:down' --bind 'k:up' --bind $toggle
    contains space $argv[2..]; and set -a args --bind 'space:toggle'
    printf '%s\n' $args
end

function record-screen --description 'Record the screen or audio only with ffmpeg (interactive)'
    for cmd in ffmpeg fzf pactl
        if not type -q $cmd
            echo "record-screen: '$cmd' not found in PATH" >&2
            return 1
        end
    end
    set -l outputs
    if test -n "$DISPLAY"; and type -q xrandr
        set outputs (xrandr --query)
    end

    # --- pick the monitor (fzf, single) ---
    # Collect connected outputs as "Xoffset\tname\tWxH+X+Y", sorted left to
    # right by X offset so we can tag each with its physical position.
    set -l rows
    for line in (printf '%s\n' $outputs | string match -r '^\S+ connected.*\d+x\d+\+\d+\+\d+.*')
        set -l name (string split -f1 ' ' $line)
        set -l geom (string match -r '\d+x\d+\+\d+\+\d+' $line)
        set -l xoff (string match -rg '^\d+x\d+\+(\d+)\+' -- $geom)
        set -a rows (printf '%s\t%s\t%s' $xoff $name $geom)
    end
    if set -q rows[1]
        set rows (printf '%s\n' $rows | sort -n)
    end

    # Each line is "label\tWxH+X+Y"; fzf shows the label, we parse the geom.
    set -l n (count $rows)
    set -l monlines
    for i in (seq $n)
        set -l parts (string split \t -- $rows[$i])
        set -l name $parts[2]
        set -l geom $parts[3]
        set -l pos
        if test $n -ge 2
            if test $n -eq 2
                set pos (test $i -eq 1; and echo left; or echo right)
            else if test $n -eq 3
                set -l three left center right
                set pos $three[$i]
            else if test $i -eq 1
                set pos left
            else if test $i -eq $n
                set pos right
            else
                set pos "$i. from left"
            end
            set name "$name ($pos)"
        end
        set -a monlines (printf '%s\t%s' $name $geom)
    end
    set -l g __AUDIO__
    if set -q monlines[1]
        set -l screen (printf '%s\n' $outputs | string match -rg 'current (\d+) x (\d+)')
        set -a monlines (printf 'All monitors\t%sx%s+0+0' $screen[1] $screen[2])
        # Sentinel row: draw a rectangle with slop and record just that region.
        set -a monlines (printf 'Select region (draw rectangle)…\t__REGION__')

        set -a monlines (printf 'Audio only (no screen)\t__AUDIO__')
        set -l pick (printf '%s\n' $monlines \
            | fzf --delimiter \t --with-nth 1 --height 40% \
                --header 'j/k: move · Tab: filter/nav · Enter: confirm' \
                (__record_screen_navargs monitor j k)); or return 1
        set g (string split -f2 \t -- $pick)
    end

    # Region: query a rectangle interactively, then fall through to the same
    # geometry parsing as the monitor case.
    if test "$g" = __REGION__
        if not type -q slop
            echo "record-screen: 'slop' not found; install it to select a region" >&2
            return 1
        end
        set g (slop -f '%wx%h+%x+%y'); or return 1
        # x11grab + libx264 (yuv420p) need even dimensions; round W/H down.
        set -l rw (string match -rg '^(\d+)x' -- $g)
        set -l rh (string match -rg '^\d+x(\d+)\+' -- $g)
        set -l rest (string replace -r '^\d+x\d+' '' -- $g)
        set g (math "$rw - $rw % 2")x(math "$rh - $rh % 2")$rest
    end
    set -l vin
    set -l vmap
    set -l venc
    set -l first_audio 0
    set -l extension opus
    set -l description 'audio only'
    if test "$g" != __AUDIO__
        set -l size (string match -rg '^(\d+x\d+)' -- $g)
        set -l offset (string replace -r '^\d+x\d+\+' '' -- $g | string replace '+' ',')
        set -l fps 30
        set vin -f x11grab -framerate $fps -video_size $size -i $DISPLAY+$offset
        set vmap -map 0:v
        set venc -c:v libx264 -g (math "$fps * 2")
        set first_audio 1
        set extension mkv
        set description "$size at $fps fps"
    end

    # --- pick audio inputs (fzf, multi) ---
    # Every source PulseAudio/PipeWire knows about — the same set pavucontrol
    # shows: real inputs (mics, webcams) plus the .monitor of each output
    # (desktop/PC audio). The default mic and PC audio are highlighted and
    # pre-selected; Space toggles, Enter confirms, Esc selects none. Multiple
    # inputs are mixed down to a single track.
    set -l defsink (pactl get-default-sink)".monitor"
    set -l defsrc (pactl get-default-source)
    # Build the list with the default PC audio and mic first (tagged in
    # brackets), then everything else, so the common picks are at the top.
    set -l deflines
    set -l otherlines
    for line in (pactl list sources | awk -F': ' '/^\tName: /{n=$2} /^\tDescription: /{print n"|"$2}')
        set -l name (string split -m1 '|' -- $line)[1]
        set -l desc (string split -m1 '|' -- $line)[2]
        if test "$name" = "$defsink"
            set -a deflines (printf '%s\t%s [default PC audio]' $name $desc)
        else if test "$name" = "$defsrc"
            set -a deflines (printf '%s\t%s [default mic]' $name $desc)
        else
            set -a otherlines (printf '%s\t%s' $name $desc)
        end
    end
    set -l srclines $deflines $otherlines

    # Pre-select the defaults, which now occupy the first rows.
    set -l preselect
    for i in (seq (count $deflines))
        set -a preselect "pos($i)+select"
    end

    set -l fzf_args --multi --ansi --delimiter \t --with-nth 2 --height 50% \
        --header 'space: select · j/k: move · Tab: filter/nav · Enter: confirm · Esc: none' \
        (__record_screen_navargs audio j k space)
    if test (count $preselect) -gt 0
        set -a fzf_args --bind 'load:'(string join '+' $preselect)'+first'
    end
    set -l picks (printf '%s\n' $srclines | fzf $fzf_args | string split -f1 \t)

    set -l ain
    set -l labels
    set -l index $first_audio
    for p in $picks
        set -a ain -f pulse -i $p
        set -a labels "[$index:a]"
        set index (math $index + 1)
    end

    # --- assemble filter graph, stream maps, and encoders ---
    set -l graph

    set -l aenc
    set -l amap
    switch (count $picks)
        case 0
            if test "$g" = __AUDIO__
                echo "No audio sources selected. Recording cancelled." >&2
                return 1
            end
            set aenc -an
        case 1
            set aenc -c:a libopus -b:a 128k
            set amap -map $first_audio:a
        case '*'
            set -a graph (string join '' $labels)"amix=inputs="(count $picks)":duration=longest[a]"
            set aenc -c:a libopus -b:a 128k
            set amap -map '[a]'
    end

    set -l fc
    if test (count $graph) -gt 0
        set fc -filter_complex (string join ';' $graph)
    end

    # --- output file ---
    set -l default_out ~/Videos/recording-(date +%Y%m%d-%H%M%S).$extension
    echo "Output file (relative paths go under ~/Videos)"
    read -l -P "Output file [$default_out]: " out
    if test -z "$out"
        set out $default_out
    else
        # read does not expand a leading ~; do it ourselves, then resolve
        # relative paths against ~/Videos rather than the current directory.
        set out (string replace -r '^~' $HOME -- $out)
        string match -q '/*' -- $out; or set out ~/Videos/$out
    end
    mkdir -p (dirname $out)

    echo
    echo "Recording $description -> $out"
    echo "Press q to stop (Ctrl-C may leave the file unfinalized)."
    echo

    ffmpeg \
        $vin \
        $ain \
        $fc \
        $vmap $venc \
        $amap $aenc \
        $out
    or echo "ffmpeg exited with an error" >&2

    echo "Output: $out"
end
