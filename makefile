release: 
	zig build -Doptimize=ReleaseFast -Dtarget="x86_64-linux-gnu" -Dstrip=true
	rsync -zvhP -e 'ssh' zig-out/bin/blog orion@138.199.144.11:~/ && ssh orion@138.199.144.11 -t 'systemctl restart blog'

debug:
	zig build -Dtarget="x86_64-linux-gnu"
	rsync -zvhP -e 'ssh' zig-out/bin/blog orion@138.199.144.11:~/

local:
	zig build run


