#!/usr/bin/perl
# 容器内调用宿主机“账号校验代理”的小客户端（只依赖 Perl 标准模块）。
#   perl auth-client.pl verify   密码从标准输入读取，用户名取自环境变量 PAM_USER
#   perl auth-client.pl list     输出飞牛普通账号，每行一个
#   perl auth-client.pl ping     探测代理是否可用
use strict;
use Socket;
use Errno;

my $sock_path = $ENV{DAVINCI_AUTH_SOCK} || "/run/davinci-auth/auth.sock";
my $op = shift(@ARGV) || "verify";
my $payload;

if ($op eq "verify") {
    my $user = $ENV{PAM_USER};
    exit 2 unless defined $user && length $user;
    my $pw = <STDIN>;
    $pw = "" unless defined $pw;
    $pw =~ s/\r?\n$//;
    $payload = "verify\n$user\n$pw";
} elsif ($op eq "list") {
    $payload = "list\n";
} elsif ($op eq "ping") {
    $payload = "ping\n";
} else {
    exit 2;
}

socket(my $s, AF_UNIX, SOCK_STREAM, 0) or exit 3;
connect($s, pack_sockaddr_un($sock_path)) or exit 3;

$SIG{ALRM} = sub { close $s; exit 4 };
$SIG{PIPE} = "IGNORE";
alarm(15);

# 直接系统调用写入，避免 Perl 的输出缓冲导致“先通知发完、后写数据”
my $sent = 0;
while ($sent < length $payload) {
    my $n = syswrite($s, $payload, length($payload) - $sent, $sent);
    exit 3 unless defined $n;
    $sent += $n;
}
shutdown($s, 1) or exit 3;
my $reply = "";
while (sysread($s, my $chunk, 4096)) { $reply .= $chunk; }
alarm(0);
close $s;

if ($op eq "list") {
    print $reply;
    exit($reply =~ /^ERR/m ? 1 : 0);
}
print $reply;
exit($reply =~ /^(OK|PONG)/ ? 0 : 1);
