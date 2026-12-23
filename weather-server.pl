#!/usr/bin/env perl
# demo-weather: 根据城市名称查询实时天气的 HTTP 服务
#
# 依赖: Perl 5.14+ 核心模块(HTTP::Tiny、JSON::PP、Encode)+ HTTP::Daemon
# 数据来源: Open-Meteo (https://open-meteo.com, 免费且无需 API Key)

use strict;
use warnings;
use utf8;

use Encode qw(decode decode_utf8);
use Getopt::Long qw(GetOptions);
use HTTP::Daemon;
use HTTP::Response;
use HTTP::Status qw(status_message);
use HTTP::Tiny;
use JSON::PP;
use URI::Escape qw(uri_escape_utf8 uri_unescape);

Getopt::Long::Configure('no_ignore_case');

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $DEFAULT_HOST     = '127.0.0.1';
my $DEFAULT_PORT     = 8080;
my $GEOCODE_URL      = 'https://geocoding-api.open-meteo.com/v1/search';
my $FORECAST_URL     = 'https://api.open-meteo.com/v1/forecast';
my $UPSTREAM_TIMEOUT = 10;

# WMO 天气代码 -> 中文描述
my %WMO_TEXT = (
    0  => '晴',
    1  => '晴间多云',
    2  => '多云',
    3  => '阴',
    45 => '雾',
    48 => '雾凇',
    51 => '小毛毛雨',
    53 => '毛毛雨',
    55 => '大毛毛雨',
    56 => '冻毛毛雨',
    57 => '强冻毛毛雨',
    61 => '小雨',
    63 => '中雨',
    65 => '大雨',
    66 => '冻雨',
    67 => '强冻雨',
    71 => '小雪',
    73 => '中雪',
    75 => '大雪',
    77 => '雪粒',
    80 => '阵雨',
    81 => '强阵雨',
    82 => '暴雨',
    85 => '阵雪',
    86 => '强阵雪',
    95 => '雷阵雨',
    96 => '雷阵雨伴有小冰雹',
    99 => '雷阵雨伴有大冰雹',
);

my @WIND_DIRS = qw(北风 东北风 东风 东南风 南风 西南风 西风 西北风);

main();

sub main {
    my %opt = (
        host => $ENV{HOST} // $DEFAULT_HOST,
        port => $ENV{PORT} // $DEFAULT_PORT,
    );
    my $help = 0;

    GetOptions(
        'host|H=s' => \$opt{host},
        'port|p=i' => \$opt{port},
        'help|h'   => \$help,
    ) or usage(1);
    usage(0) if $help;

    die "端口必须在 1-65535 之间: $opt{port}\n"
        unless $opt{port} >= 1 && $opt{port} <= 65535;

    my $daemon = HTTP::Daemon->new(
        LocalAddr => $opt{host},
        LocalPort => $opt{port},
        ReuseAddr => 1,
        Listen    => 128,
    ) or die "无法监听 $opt{host}:$opt{port}: $!\n";

    my $base = "http://$opt{host}:$opt{port}";
    print "demo-weather 服务已启动: $base\n";
    print "健康检查: curl '$base/health'\n";
    print "查询天气: curl -G '$base/weather' --data-urlencode 'city=北京'\n";
    print "按 Ctrl+C 停止服务\n";

    $SIG{PIPE} = 'IGNORE';
    $SIG{INT}  = $SIG{TERM} = sub { print "\n服务已停止\n"; exit 0; };
    $SIG{CHLD} = 'IGNORE';

    while (my $conn = $daemon->accept) {
        my $pid = fork();
        if (defined $pid && $pid == 0) {
            # 子进程: 处理单个连接（退出时自动关闭监听套接字）
            $SIG{CHLD} = 'DEFAULT';
            eval { handle_connection($conn) };
            warn "[error] $@" if $@;
            $conn->close;
            exit 0;
        }
        if (!defined $pid) {
            # fork 不可用时退化为串行处理
            eval { handle_connection($conn) };
            warn "[error] $@" if $@;
        }
        $conn->close;
    }
    return 0;
}

sub usage {
    my ($exit_code) = @_;
    my $fh = $exit_code ? \*STDERR : \*STDOUT;
    print $fh <<"USAGE";
用法: perl weather-server.pl [选项]

选项:
  -H, --host <地址>   监听地址（默认 127.0.0.1，也可用环境变量 HOST）
  -p, --port <端口>   监听端口（默认 8080，也可用环境变量 PORT）
  -h, --help          显示帮助信息

接口:
  GET /weather?city=<城市名>   查询城市天气（返回 JSON）
  GET /weather/<城市名>        同上
  GET /health                  健康检查
USAGE
    exit $exit_code;
}

sub handle_connection {
    my ($conn) = @_;
    $conn->timeout(15);

    my $req = $conn->get_request;
    return unless $req;

    my $res = eval { route($req) };
    if (!$res) {
        my $err = $@ || 'unknown error';
        $err =~ s/\s+\z//;
        warn "[error] request failed: $err\n";
        $res = json_response(500, { error => '服务器内部错误', code => 'internal_error' });
    }

    $res->request($req);
    $conn->send_response($res);

    my $uri_text = $req->uri // '';
    $uri_text = decode_utf8($uri_text) unless utf8::is_utf8($uri_text);
    printf STDERR "[%s] %s %s -> %d\n",
        scalar localtime, $req->method, $uri_text, $res->code;
}

sub route {
    my ($req) = @_;
    my $method = uc($req->method // '');
    my $uri    = $req->uri;
    my $path   = $uri->path // '/';

    $path =~ s{(?<=.)/+\z}{};
    $path = '/' if $path eq '';

    if ($method ne 'GET' && $method ne 'HEAD') {
        return json_response(
            405,
            { error => "不支持的请求方法: $method，请使用 GET", code => 'method_not_allowed' },
            ['Allow' => 'GET, HEAD'],
        );
    }

    return json_response(200, { status => 'ok' }) if $path eq '/health';

    if ($path eq '/') {
        return json_response(200, {
            service   => 'demo-weather',
            endpoints => [
                '/weather?city=<城市名>',
                '/weather/<城市名>',
                '/health',
            ],
        });
    }

    if ($path eq '/weather') {
        my $params = parse_query($uri->query // '');
        return weather_endpoint($params->{city});
    }

    if ($path =~ m{\A/weather/(.+)\z}) {
        return weather_endpoint(decode_input(uri_unescape($1)));
    }

    return json_response(404, { error => "未知路径: $path", code => 'not_found' });
}

sub weather_endpoint {
    my ($city) = @_;
    $city = '' unless defined $city;
    $city =~ s/\A\s+|\s+\z//g;

    if ($city eq '') {
        return json_response(400, {
            error => '缺少城市名称，请使用 /weather?city=北京 或 /weather/北京',
            code  => 'missing_city',
        });
    }

    if (length($city) > 100) {
        return json_response(400, { error => '城市名称过长', code => 'invalid_city' });
    }

    my ($status, $payload) = fetch_weather($city);
    return json_response($status, $payload);
}

sub fetch_weather {
    my ($city) = @_;

    my $geo_url = $GEOCODE_URL
        . '?name=' . uri_escape_utf8($city)
        . '&count=1&language=zh&format=json';
    my ($geo, $err) = http_get_json($geo_url);
    return (502, { error => $err, code => 'upstream_error' }) if $err;

    my $place = (ref($geo) eq 'HASH'
            && ref($geo->{results}) eq 'ARRAY'
            && @{ $geo->{results} })
        ? $geo->{results}[0]
        : undef;

    if (!$place) {
        return (404, { error => "未找到城市: $city", code => 'city_not_found' });
    }

    my $fc_url = $FORECAST_URL
        . '?latitude='  . $place->{latitude}
        . '&longitude=' . $place->{longitude}
        . '&current=temperature_2m,relative_humidity_2m,apparent_temperature,'
        . 'precipitation,weather_code,wind_speed_10m,wind_direction_10m'
        . '&daily=temperature_2m_max,temperature_2m_min'
        . '&timezone=auto&forecast_days=1';
    my ($fc, $ferr) = http_get_json($fc_url);
    return (502, { error => $ferr, code => 'upstream_error' }) if $ferr;

    my $cur = (ref($fc) eq 'HASH' && ref($fc->{current}) eq 'HASH')
        ? $fc->{current}
        : undef;
    if (!$cur) {
        return (502, { error => '天气数据源返回的数据不完整', code => 'upstream_error' });
    }

    my @regions;
    for my $r ($place->{admin1}, $place->{admin2}) {
        next unless defined $r && length $r;
        push @regions, $r if !@regions || $regions[-1] ne $r;
    }

    my $daily = ref($fc->{daily}) eq 'HASH' ? $fc->{daily} : {};
    my $units = ref($fc->{current_units}) eq 'HASH' ? $fc->{current_units} : {};

    my $max_t = ref($daily->{temperature_2m_max}) eq 'ARRAY'
        ? $daily->{temperature_2m_max}[0]
        : undef;
    my $min_t = ref($daily->{temperature_2m_min}) eq 'ARRAY'
        ? $daily->{temperature_2m_min}[0]
        : undef;

    my %payload = (
        city       => $place->{name} // $city,
        country    => $place->{country},
        region     => (@regions ? join(' ', @regions) : undef),
        latitude   => $place->{latitude},
        longitude  => $place->{longitude},
        timezone   => $fc->{timezone} // $place->{timezone},
        updated_at => $cur->{time},
        current    => {
            temperature          => $cur->{temperature_2m},
            apparent_temperature => $cur->{apparent_temperature},
            humidity             => $cur->{relative_humidity_2m},
            precipitation        => $cur->{precipitation},
            weather_code         => $cur->{weather_code},
            condition            => weather_text($cur->{weather_code}),
            wind_speed           => $cur->{wind_speed_10m},
            wind_direction       => $cur->{wind_direction_10m},
            wind_direction_text  => wind_direction_text($cur->{wind_direction_10m}),
        },
        today => {
            max_temperature => $max_t,
            min_temperature => $min_t,
        },
        units => {
            temperature   => $units->{temperature_2m} // '°C',
            humidity      => $units->{relative_humidity_2m} // '%',
            precipitation => $units->{precipitation} // 'mm',
            wind_speed    => $units->{wind_speed_10m} // 'km/h',
        },
        source => 'open-meteo.com',
    );

    return (200, \%payload);
}

sub http_get_json {
    my ($url) = @_;

    my $http = HTTP::Tiny->new(
        timeout => $UPSTREAM_TIMEOUT,
        agent   => 'demo-weather/1.0',
    );
    my $res = eval { $http->get($url) };
    if ($@) {
        my $e = $@;
        $e =~ s/\s+\z//;
        return (undef, "请求天气数据源失败: $e");
    }
    if (!$res->{success}) {
        return (undef, "天气数据源返回错误: HTTP $res->{status} $res->{reason}");
    }

    my $data = eval { JSON::PP->new->utf8->decode($res->{content}) };
    if ($@) {
        return (undef, '天气数据源返回了无法解析的 JSON');
    }
    return ($data, undef);
}

sub weather_text {
    my ($code) = @_;
    return '未知' unless defined $code;
    return $WMO_TEXT{$code} // "未知天气($code)";
}

sub wind_direction_text {
    my ($deg) = @_;
    return undef unless defined $deg;
    my $idx = int((($deg % 360) + 22.5) / 45) % 8;
    return $WIND_DIRS[$idx];
}

sub parse_query {
    my ($qs) = @_;
    my %params;
    for my $pair (split /[&;]/, $qs) {
        next unless length $pair;
        my ($k, $v) = split /=/, $pair, 2;
        $k //= '';
        $v //= '';
        $k =~ tr/+/ /;
        $v =~ tr/+/ /;
        $k = decode_input(uri_unescape($k));
        $v = decode_input(uri_unescape($v));
        $params{$k} = $v unless exists $params{$k};
    }
    return \%params;
}

# 将客户端传入的字节串解码为字符: 优先 UTF-8,
# 失败时回退 cp936/GBK(中文 Windows 终端里的 curl 常以 GBK 发送)
sub decode_input {
    my ($bytes) = @_;
    return '' unless defined $bytes;
    my $str = eval { decode('UTF-8', $bytes, Encode::FB_CROAK) };
    return $str if defined $str;
    $str = eval { decode('cp936', $bytes, Encode::FB_CROAK) };
    return $str if defined $str;
    return decode_utf8($bytes);
}

sub json_response {
    my ($code, $data, $extra_headers) = @_;

    my $body = JSON::PP->new->utf8->canonical(1)->pretty(1)->encode($data);
    my $res = HTTP::Response->new(
        $code,
        status_message($code),
        [
            'Content-Type'   => 'application/json; charset=utf-8',
            'Content-Length' => length($body),
            'Cache-Control'  => 'no-store',
            @{ $extra_headers || [] },
        ],
        $body,
    );
    return $res;
}
