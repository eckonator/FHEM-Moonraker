################################################################################
# $Id: 98_Moonraker.pm 00001 2026-12-30 00:00:00Z markus $
#
# FHEM module for Klipper 3D printers via Moonraker (websocket JSON-RPC)
#  - status pushed by Moonraker (printer.objects.subscribe), no polling
#  - remaining time, end time and layer from the file metadata (slicer estimate)
#  - control: pause, resume, cancel, temperatures, fan, speed, flow, G-code, macros
#  - optional camera snapshot from any HTTP JPEG URL (e.g. an IP camera)
#
# Moonraker API: https://moonraker.readthedocs.io/en/latest/web_api/
# by Markus Eckert https://github.com/eckonator/
#
# This file is part of fhem.
# Fhem is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 2 of the License, or
# (at your option) any later version.
################################################################################
package main;

use strict;
use warnings;
use DevIo;
use HttpUtils;
use Time::HiRes qw(gettimeofday);
use POSIX qw(strftime);
use Encode ();
use MIME::Base64 ();

use vars qw(%defs %attr %readyfnlist $init_done $readingFnAttributes);

my $Moonraker_VERSION = "1.1.1";
my $Moonraker_json;

##############################################################################
sub Moonraker_Initialize {
  my ($hash) = @_;

  $hash->{DefFn}       = \&Moonraker_Define;
  $hash->{UndefFn}     = \&Moonraker_Undef;
  $hash->{DeleteFn}    = \&Moonraker_Delete;
  $hash->{RenameFn}    = \&Moonraker_Rename;
  $hash->{SetFn}       = \&Moonraker_Set;
  $hash->{GetFn}       = \&Moonraker_Get;
  $hash->{AttrFn}      = \&Moonraker_Attr;
  $hash->{ReadFn}      = \&Moonraker_Read;
  $hash->{ReadyFn}     = \&Moonraker_Ready;
  $hash->{FW_detailFn} = \&Moonraker_DetailFn;

  $hash->{AttrList} =
    "disable:0,1 ".
    "updateInterval ".
    "hostReadings:1,0 ".
    "snapshotUrl ".
    "snapshotPath ".
    "snapshotInterval ".
    "snapshotOnFinish:0,1 ".
    $readingFnAttributes;

  return undef;
}

##############################################################################
# helpers
##############################################################################
# with unicodeEncoding DevIo hands over / expects characters, otherwise bytes
sub Moonraker_newJson {
  my $j = eval { require JSON; JSON->new } // do { require JSON::PP; JSON::PP->new };
  return $j->utf8($main::unicodeEncoding ? 0 : 1)->allow_nonref(1)->canonical(1);
}

sub Moonraker_json {
  $Moonraker_json //= Moonraker_newJson();
  return $Moonraker_json;
}

# character string -> what readings expect
sub Moonraker_bytes {
  my ($v) = @_;
  return $v if(!defined($v) || $main::unicodeEncoding);
  return utf8::is_utf8($v) ? Encode::encode_utf8($v) : $v;
}

sub Moonraker_secretKey {
  my ($name, $k) = @_;
  return "Moonraker_${name}_$k";
}

sub Moonraker_storeSecret {
  my ($hash, $k, $v) = @_;
  my $err = setKeyValue(Moonraker_secretKey($hash->{NAME}, $k), $v);
  Log3 $hash->{NAME}, 1, "$hash->{NAME}: cannot store $k: $err" if($err);
  return $err;
}

sub Moonraker_readSecret {
  my ($hash, $k) = @_;
  my ($err, $v) = getKeyValue(Moonraker_secretKey($hash->{NAME}, $k));
  return (defined($v) && $v ne '') ? $v : undef;
}

sub Moonraker_round1 {
  my ($v) = @_;
  return undef if(!defined($v) || $v !~ m/^-?[\d.]+(e-?\d+)?$/i);
  return sprintf("%.1f", $v) + 0;
}

sub Moonraker_pct {
  my ($v) = @_;
  return undef if(!defined($v) || $v !~ m/^-?[\d.]+(e-?\d+)?$/i);
  return int($v * 100 + 0.5);
}

sub Moonraker_isActive {
  my ($s) = @_;
  return (($s // '') =~ m/^(printing|paused)$/) ? 1 : 0;
}

sub Moonraker_isConnected {
  my ($hash) = @_;
  return (($hash->{helper}{conn} // '') eq 'connected' && DevIo_IsOpen($hash)) ? 1 : 0;
}

##############################################################################
# define / undef / delete / rename
##############################################################################
sub Moonraker_Define {
  my ($hash, $def) = @_;
  my @a = split(/\s+/, $def);

  return "Usage: define <name> Moonraker <IP|hostname>[:<port>]" if(@a != 3);

  my ($name, undef, $hp) = @a;
  my ($host, $port) = split(/:/, $hp, 2);
  $port = 7125 if(!defined($port) || $port eq '');
  return "Moonraker: invalid port '$port'" if($port !~ m/^\d+$/);

  # redefine / modify: drop old connection and timers
  Moonraker_Close($hash) if($hash->{HOST});
  RemoveInternalTimer($hash);

  $hash->{HOST}          = $host;
  $hash->{PORT}          = $port;
  $hash->{VERSION}       = $Moonraker_VERSION;
  $hash->{DeviceName}    = "ws:$host:$port/websocket";
  $hash->{nextOpenDelay} = 30;
  $hash->{helper}{st}    = {};
  $hash->{helper}{meta}  = {};
  $hash->{helper}{id}    = 0;
  $hash->{helper}{pending} = {};
  $hash->{helper}{conn}  = '';

  readingsSingleUpdate($hash, 'connection', 'disconnected', 0);

  InternalTimer(gettimeofday() + 1, \&Moonraker_Connect, $hash, 0);
  InternalTimer(gettimeofday() + 5, \&Moonraker_Tick, $hash, 0);
  return undef;
}

sub Moonraker_Undef {
  my ($hash, $arg) = @_;
  RemoveInternalTimer($hash);
  Moonraker_Close($hash);
  return undef;
}

sub Moonraker_Delete {
  my ($hash, $name) = @_;
  setKeyValue(Moonraker_secretKey($name, $_), undef) for(qw(apiKey snapshotAuth));
  return undef;
}

sub Moonraker_Rename {
  my ($new, $old) = @_;
  for my $k (qw(apiKey snapshotAuth)) {
    my ($err, $v) = getKeyValue(Moonraker_secretKey($old, $k));
    next if(!defined($v));
    setKeyValue(Moonraker_secretKey($new, $k), $v);
    setKeyValue(Moonraker_secretKey($old, $k), undef);
  }
  return undef;
}

##############################################################################
# connection handling
##############################################################################
sub Moonraker_Connect {
  my ($hash) = @_;
  return if(IsDisabled($hash->{NAME}));
  Moonraker_Close($hash);
  Moonraker_Open($hash, 0);
}

sub Moonraker_Open {
  my ($hash, $reopen) = @_;
  my $name = $hash->{NAME};

  delete($hash->{'.WSBUF'});
  delete($hash->{DevIoJustClosed});    # else DevIo_OpenDev silently does nothing after a drop
  $hash->{helper}{jp}       = Moonraker_newJson();
  $hash->{helper}{pending}  = {};
  $hash->{helper}{conn}     = 'connecting';
  $hash->{helper}{lastOpen} = gettimeofday();

  my $key = Moonraker_readSecret($hash, 'apiKey');
  if(defined($key)) {
    $hash->{header} = { 'X-Api-Key' => $key };
  } else {
    delete($hash->{header});
  }

  return DevIo_OpenDev($hash, $reopen, \&Moonraker_DoInit, sub {
    my ($h, $err) = @_;
    if($err) {
      Log3 $name, 4, "$name: connect to $h->{DeviceName} failed: $err";
      $h->{helper}{conn} = '';
      readingsSingleUpdate($h, 'lastError', $err, 1)
        if(ReadingsVal($name, 'lastError', '') ne $err);
    }
  });
}

# called about once per second by fhem.pl while disconnected; keep it cheap
sub Moonraker_Ready {
  my ($hash) = @_;
  return if(IsDisabled($hash->{NAME}));
  return if($hash->{NEXT_OPEN} && gettimeofday() < $hash->{NEXT_OPEN});
  return Moonraker_Open($hash, 1) if(DevIo_getState($hash) eq 'disconnected');
  return undef;
}

# called by DevIo after the websocket handshake
sub Moonraker_DoInit {
  my ($hash) = @_;
  $hash->{helper}{conn}   = 'connected';
  $hash->{helper}{lastRx} = gettimeofday();
  delete($hash->{helper}{subscribed});

  readingsSingleUpdate($hash, 'connection', 'connected', 1);
  Log3 $hash->{NAME}, 3, "$hash->{NAME}: connected to $hash->{DeviceName}";

  Moonraker_Call($hash, 'server.connection.identify', {
    client_name => 'FHEM', version => $Moonraker_VERSION,
    type => 'other', url => 'https://fhem.de' });
  Moonraker_ServerInfo($hash);
  return undef;
}

# explicit close without automatic reconnect (undef, disable, before reconnect)
sub Moonraker_Close {
  my ($hash) = @_;
  if(DevIo_IsOpen($hash)) {
    syswrite($hash->{TCPDev}, DevIo_MaskWS(0x8, pack('n', 1000)))
      if($hash->{WEBSOCKET} && $hash->{TCPDev});
    DevIo_CloseDev($hash);
  }
  delete($readyfnlist{"$hash->{NAME}.$hash->{DeviceName}"}) if($hash->{DeviceName});
  delete($hash->{NEXT_OPEN});
  Moonraker_Lost($hash);
}

# connection lost: close and let ReadyFn reconnect after $delay s
sub Moonraker_Drop {
  my ($hash, $reason, $delay) = @_;
  my $name = $hash->{NAME};
  Log3 $name, 3, "$name: disconnected".($reason ? " ($reason)" : "");

  if(defined($hash->{FD})) {
    DevIo_Disconnected($hash);           # closes and registers for ReadyFn
  } else {
    $readyfnlist{"$name.$hash->{DeviceName}"} = $hash;
  }
  $hash->{NEXT_OPEN} = gettimeofday() + ($delay // 10);
  Moonraker_Lost($hash);
}

sub Moonraker_Lost {
  my ($hash) = @_;
  $hash->{helper}{conn}    = '';
  $hash->{helper}{pending} = {};
  delete($hash->{helper}{subscribed});
  return if(ReadingsVal($hash->{NAME}, 'connection', '') eq 'disconnected');
  readingsBeginUpdate($hash);
  readingsBulkUpdate($hash, 'connection', 'disconnected');
  readingsBulkUpdate($hash, 'state', 'disconnected');
  readingsEndUpdate($hash, 1);
}

##############################################################################
# JSON-RPC
##############################################################################
# returns undef or an error text (for set)
sub Moonraker_Call {
  my ($hash, $method, $params, $cb) = @_;
  return "$hash->{NAME}: not connected to Moonraker" if(!Moonraker_isConnected($hash));

  my $id  = ++$hash->{helper}{id};
  my $msg = { jsonrpc => '2.0', method => $method, id => $id };
  $msg->{params} = $params if(defined($params));
  $hash->{helper}{pending}{$id} = { method => $method, cb => $cb, t => gettimeofday() };

  my $txt = Moonraker_json()->encode($msg);
  Log3 $hash->{NAME}, 5, "$hash->{NAME}: send $method (id $id)";
  DevIo_SimpleWrite($hash, $txt, 2);
  return undef;
}

sub Moonraker_Gcode {
  my ($hash, $script) = @_;
  return Moonraker_Call($hash, 'printer.gcode.script', { script => $script }, sub {
    my ($h, $r, $err) = @_;
    readingsSingleUpdate($h, 'lastGcodeError', Moonraker_bytes($err), 1) if(defined($err));
  });
}

sub Moonraker_Read {
  my ($hash) = @_;
  my $name = $hash->{NAME};

  my $buf = DevIo_SimpleRead($hash);
  if(!defined($buf)) {                   # closed (DevIo already cleaned up)
    Moonraker_Drop($hash, 'connection closed by Moonraker');
    return;
  }
  $hash->{helper}{lastRx} = gettimeofday();
  return if($buf eq '');                 # incomplete frame, ping or pong

  # one read may contain several JSON messages (one per websocket frame)
  my $jp = $hash->{helper}{jp} //= Moonraker_newJson();
  my @msgs = eval { $jp->incr_parse($buf) };
  if($@) {
    Log3 $name, 2, "$name: invalid JSON from Moonraker: $@";
    $hash->{helper}{jp} = Moonraker_newJson();
    return;
  }
  for my $m (@msgs) {
    next if(ref($m) ne 'HASH');
    eval { Moonraker_Dispatch($hash, $m); 1 } or
      Log3 $name, 1, "$name: error handling message: $@";
    last if(!Moonraker_isConnected($hash));
  }
}

sub Moonraker_Dispatch {
  my ($hash, $m) = @_;
  my $name = $hash->{NAME};

  # answer to one of our calls
  if(defined($m->{id}) && !defined($m->{method})) {
    my $p = delete($hash->{helper}{pending}{$m->{id}});
    return if(!$p);
    if(defined($m->{error})) {
      my $e = ref($m->{error}) eq 'HASH' ? ($m->{error}{message} // 'error') : "$m->{error}";
      Log3 $name, 3, "$name: $p->{method} failed: $e";
      $p->{cb}->($hash, undef, $e) if($p->{cb});
      return;
    }
    $p->{cb}->($hash, $m->{result}, undef) if($p->{cb});
    return;
  }

  # notifications
  my $meth   = $m->{method} // return;
  my $params = ref($m->{params}) eq 'ARRAY' ? $m->{params} : [];

  if($meth eq 'notify_status_update') {
    Moonraker_MergeStatus($hash, $params->[0], 0);

  } elsif($meth eq 'notify_proc_stat_update') {
    my $p = $params->[0];
    if(ref($p) eq 'HASH') {
      $hash->{helper}{host}{cpuTemp} = $p->{cpu_temp};
      $hash->{helper}{host}{cpu} = $p->{system_cpu_usage}{cpu}
        if(ref($p->{system_cpu_usage}) eq 'HASH');
    }

  } elsif($meth eq 'notify_klippy_ready') {
    Moonraker_SetKlippy($hash, 'ready');
    Moonraker_Subscribe($hash);

  } elsif($meth eq 'notify_klippy_shutdown') {
    Moonraker_SetKlippy($hash, 'shutdown');

  } elsif($meth eq 'notify_klippy_disconnected') {
    delete($hash->{helper}{subscribed});
    Moonraker_SetKlippy($hash, 'disconnected');

  } elsif($meth eq 'notify_gcode_response') {
    my $l = $params->[0];
    if(defined($l) && $l =~ m/^!!\s*(.*)$/s) {
      readingsSingleUpdate($hash, 'lastGcodeError', Moonraker_bytes($1), 1);
    }
  }
}

sub Moonraker_SetKlippy {
  my ($hash, $s) = @_;
  $hash->{helper}{st}{webhooks}{state} = $s;
  Moonraker_ScheduleUpdate($hash, 1);
}

sub Moonraker_ServerInfo {
  my ($hash) = @_;
  $hash->{helper}{lastInfo} = gettimeofday();
  return Moonraker_Call($hash, 'server.info', undef, sub {
    my ($h, $r, $err) = @_;
    return if(ref($r) ne 'HASH');
    $h->{MOONRAKER_VERSION} = $r->{moonraker_version} if($r->{moonraker_version});
    my $ks = $r->{klippy_state} // 'unknown';
    Moonraker_SetKlippy($h, $ks) if(!$h->{helper}{subscribed});
    Moonraker_Subscribe($h) if($ks eq 'ready' && !$h->{helper}{subscribed});
  });
}

sub Moonraker_Subscribe {
  my ($hash) = @_;
  return Moonraker_Call($hash, 'printer.objects.list', undef, sub {
    my ($h, $r, $err) = @_;
    return if(ref($r) ne 'HASH' || ref($r->{objects}) ne 'ARRAY');

    my %have = map { $_ => 1 } @{$r->{objects}};
    my %sub = (
      webhooks       => [qw(state state_message)],
      print_stats    => undef,
      virtual_sdcard => [qw(progress is_active)],
      display_status => undef,
      extruder       => [qw(temperature target power)],
      heater_bed     => [qw(temperature target power)],
      fan            => ['speed'],
      gcode_move     => [qw(speed_factor extrude_factor)],
      toolhead       => ['homed_axes'],
      idle_timeout   => ['state'],
      pause_resume   => ['is_paused'],
    );
    delete($sub{$_}) for(grep { !$have{$_} } keys %sub);

    my (@macros, @sensors, @temps);
    for my $o (sort keys %have) {
      if($o =~ m/^gcode_macro (\S+)$/) {
        push(@macros, $1) if($1 !~ m/^_/);
      } elsif($o =~ m/^filament_(switch|motion)_sensor \S+$/) {
        $sub{$o} = [qw(filament_detected enabled)];
        push(@sensors, $o);
      } elsif($o =~ m/^(temperature_sensor|temperature_fan) \S+$/) {
        $sub{$o} = ['temperature'];
        push(@temps, $o);
      }
    }
    $h->{helper}{macros}  = \@macros;
    $h->{MACROS}          = join(',', @macros);   # for the webapp (jsonlist2)
    $h->{helper}{sensors} = \@sensors;
    $h->{helper}{temps}   = \@temps;

    Moonraker_Call($h, 'printer.objects.subscribe', { objects => \%sub }, sub {
      my ($h2, $r2, $err2) = @_;
      return if(ref($r2) ne 'HASH');
      $h2->{helper}{subscribed} = 1;
      $h2->{helper}{st} = {};
      delete($h2->{helper}{metaFile});        # fetch the metadata again
      Moonraker_MergeStatus($h2, $r2->{status}, 1);
    });

    # camera configured in Moonraker, used when the attribute snapshotUrl is not set
    Moonraker_Call($h, 'server.webcams.list', undef, sub {
      my ($h2, $r2) = @_;
      delete($h2->{WEBCAM_SNAPSHOT});
      return if(ref($r2) ne 'HASH' || ref($r2->{webcams}) ne 'ARRAY');
      my ($cam) = grep { ref($_) eq 'HASH' && ($_->{enabled} // 1) && ($_->{snapshot_url} // '') ne '' } @{$r2->{webcams}};
      return if(!$cam);
      my $u = $cam->{snapshot_url};
      $u = "http://$h2->{HOST}$u" if($u =~ m,^/,);
      $h2->{WEBCAM_SNAPSHOT} = $u if($u =~ m,^https?://,);
    });

    # heater limits for the set sliders
    Moonraker_Call($h, 'printer.objects.query', { objects => { configfile => ['settings'] } }, sub {
      my ($h2, $r2) = @_;
      my $s = ref($r2) eq 'HASH' ? $r2->{status}{configfile}{settings} : undef;
      return if(ref($s) ne 'HASH');
      $h2->{helper}{maxBed}    = int($s->{heater_bed}{max_temp}) if(ref($s->{heater_bed}) eq 'HASH' && $s->{heater_bed}{max_temp});
      $h2->{helper}{maxNozzle} = int($s->{extruder}{max_temp})   if(ref($s->{extruder}) eq 'HASH' && $s->{extruder}{max_temp});
    });
  });
}

##############################################################################
# status handling
##############################################################################
sub Moonraker_MergeStatus {
  my ($hash, $diff, $force) = @_;
  return if(ref($diff) ne 'HASH');
  my $st = $hash->{helper}{st};
  my $important = $force ? 1 : 0;

  for my $obj (keys %$diff) {
    my $d = $diff->{$obj};
    next if(ref($d) ne 'HASH');
    for my $k (keys %$d) {
      my $old = $st->{$obj}{$k};
      $st->{$obj}{$k} = $d->{$k};
      next if($important || ref($d->{$k}));
      if(($obj eq 'print_stats' && $k =~ m/^(state|filename|message)$/) ||
         $obj =~ m/^(webhooks|pause_resume|idle_timeout|filament_)/) {
        $important = 1 if(!defined($old) || !defined($d->{$k}) || "$old" ne "$d->{$k}");
      }
    }
  }

  # new file: fetch slicer metadata (estimated time, layer height, ...)
  my $fn = $st->{print_stats}{filename} // '';
  if($fn ne ($hash->{helper}{metaFile} // '')) {
    $hash->{helper}{metaFile} = $fn;
    $hash->{helper}{meta} = {};
    if($fn ne ($hash->{helper}{jobFile} // '')) {   # really another job
      $hash->{helper}{jobFile} = $fn;
      delete($hash->{helper}{$_}) for(qw(layerFb layerCand posZ startTs));
    }
    if($fn ne '') {
      Moonraker_Call($hash, 'server.files.metadata', { filename => $fn }, sub {
        my ($h, $r) = @_;
        return if(ref($r) ne 'HASH' || ($h->{helper}{metaFile} // '') ne $fn);
        $h->{helper}{meta} = $r;
        Moonraker_ScheduleUpdate($h, 1);
      });
    }
  }
  Moonraker_ScheduleUpdate($hash, $important);
}

# readings at most every updateInterval seconds, state changes immediately
sub Moonraker_ScheduleUpdate {
  my ($hash, $now) = @_;
  my $iv = AttrVal($hash->{NAME}, 'updateInterval', 5);
  my $t  = gettimeofday();
  if($now || $t - ($hash->{helper}{lastUpdate} // 0) >= $iv) {
    RemoveInternalTimer($hash, \&Moonraker_UpdateTimer);
    $hash->{helper}{updPending} = 0;
    Moonraker_UpdateReadings($hash);
    return;
  }
  return if($hash->{helper}{updPending});
  $hash->{helper}{updPending} = 1;
  InternalTimer($hash->{helper}{lastUpdate} + $iv, \&Moonraker_UpdateTimer, $hash, 0);
}

sub Moonraker_UpdateTimer {
  my ($hash) = @_;
  $hash->{helper}{updPending} = 0;
  Moonraker_UpdateReadings($hash);
}

sub Moonraker_Layer {
  my ($hash, $active, $total) = @_;
  my $meta = $hash->{helper}{meta};
  my $lh   = $meta->{layer_height};
  my $flh  = $meta->{first_layer_height} // $lh;
  my $z    = $hash->{helper}{posZ};
  return $hash->{helper}{layerFb} if(!$active || !$lh || $lh <= 0 || !defined($z) || $z <= 0);

  my $c = int(($z - $flh) / $lh + 0.5) + 1;
  $c = 1 if($c < 1);
  $c = $total if(defined($total) && $c > $total);
  my $cur  = $hash->{helper}{layerFb} // 0;
  my $prev = $hash->{helper}{layerCand};
  # a single sample far above is probably a Z hop: accept it only when confirmed
  if($c >= $cur) {
    if($cur == 0 || $c <= $cur + 2) {
      $hash->{helper}{layerFb} = $c;
    } elsif(defined($prev) && $prev > $cur + 2) {
      $hash->{helper}{layerFb} = $c < $prev ? $c : $prev;
    }
  }
  $hash->{helper}{layerCand} = $c;
  return $hash->{helper}{layerFb};
}

sub Moonraker_UpdateReadings {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  $hash->{helper}{lastUpdate} = gettimeofday();

  my $st   = $hash->{helper}{st};
  my $meta = $hash->{helper}{meta} // {};
  my $ps   = ref($st->{print_stats}) eq 'HASH' ? $st->{print_stats} : {};
  my %r;

  # status not (yet) known, e.g. right after define/reconnect: only connection and host readings,
  # otherwise progress, layer, temperatures ... would be written as 0
  if(!$hash->{helper}{subscribed} || ref($st->{print_stats}) ne 'HASH') {
    if(AttrVal($name, 'hostReadings', 1)) {
      my $hs = $hash->{helper}{host} // {};
      $r{hostCpuTemp}  = Moonraker_round1($hs->{cpuTemp});
      $r{hostCpuUsage} = defined($hs->{cpu}) ? int($hs->{cpu} + 0.5) : undef;
    }
    my $ks0 = $st->{webhooks}{state};
    if(!Moonraker_isConnected($hash))       { $r{state} = 'disconnected'; }
    elsif(defined($ks0) && $ks0 ne 'ready') { $r{state} = "klippy $ks0"; }
    readingsBeginUpdate($hash);
    for my $k (sort keys %r) {
      next if(!defined($r{$k}));
      readingsBulkUpdateIfChanged($hash, $k, Moonraker_bytes($r{$k}));
    }
    readingsEndUpdate($hash, 1);
    return;
  }

  # klippy / job state
  my $ks = $st->{webhooks}{state} // 'unknown';
  $r{klippyState} = $ks;
  if(defined(my $km = $st->{webhooks}{state_message})) {
    ($km) = split(/\n/, $km);
    $r{klippyMessage} = (defined($km) && $km ne '') ? $km : '-';
  }
  my $gs = $ps->{state};
  $r{printState} = $gs if(defined($gs));
  $gs //= '';
  my $active = Moonraker_isActive($gs);

  # progress: M73 value of the slicer if present, else file position
  my $p  = $st->{display_status}{progress};
  my $sd = $st->{virtual_sdcard}{progress} // 0;
  $p = $sd if(!defined($p) || ($p == 0 && $sd > 0));
  $p = 1 if($gs eq 'complete');
  my $prog = int($p * 100);
  $r{progress} = $prog;

  my $fn = $ps->{filename} // '';
  my $pn = $fn;
  $pn =~ s,^.*/,,;
  $pn =~ s/\.(gcode|gco|g)$//i;
  $r{gcodeFile} = $fn eq '' ? '-' : $fn;
  $r{printName} = $pn eq '' ? '-' : $pn;

  my $pd = $ps->{print_duration} // 0;   # without heating and pauses
  my $td = $ps->{total_duration} // 0;
  $r{printDuration} = int($pd / 60);
  $r{filamentUsed}  = sprintf("%.2f", ($ps->{filament_used} // 0) / 1000) + 0;   # m

  # remaining time: slicer estimate, blended with the file progress later on
  my $est = $meta->{estimated_time};
  my $rem;
  if($active) {
    my $slicer = (defined($est) && $est > 0) ? $est - $pd : undef;
    my $file   = ($p > 0.01 && $pd > 0) ? $pd / $p - $pd : undef;
    if(defined($slicer) && defined($file)) {
      $rem = $p < 0.05 ? $slicer : (1 - $p) * $slicer + $p * $file;
    } else {
      $rem = $slicer // $file;
    }
    $rem = 0 if(defined($rem) && $rem < 0);
  }
  my $remMin = defined($rem) ? int($rem / 60 + 0.5) : 0;
  $r{remainingTime}     = $remMin;
  $r{remainingTimeHHMM} = sprintf("%d:%02d", int($remMin / 60), $remMin % 60);
  $r{endTime} = ($active && $remMin > 0)
              ? strftime("%H:%M", localtime(time() + $remMin * 60)) : '-';
  if($fn ne '') {
    $r{estimatedTime}  = defined($est) ? int($est / 60 + 0.5) : '-';
    $r{filamentWeight} = defined($meta->{filament_weight_total})
                       ? sprintf("%.1f", $meta->{filament_weight_total}) + 0 : '-';
  }

  if($active) {
    $hash->{helper}{startTs} //= time() - $td;
    $r{startTime} = strftime("%Y-%m-%d %H:%M:%S", localtime($hash->{helper}{startTs}));
  }

  # layers: SET_PRINT_STATS_INFO if the slicer sends it, else from Z
  my $info = ref($ps->{info}) eq 'HASH' ? $ps->{info} : {};
  my $total = $info->{total_layer} || $meta->{layer_count};
  my $lh    = $meta->{layer_height};
  if(!defined($total) && $lh && $lh > 0 && $meta->{object_height}) {
    my $flh = $meta->{first_layer_height} // $lh;
    $total = int(($meta->{object_height} - $flh) / $lh + 0.5) + 1;
  }
  my $layer = $info->{current_layer} // Moonraker_Layer($hash, $active, $total);
  $layer = $total if($gs eq 'complete' && defined($total));
  $r{layer}       = $layer // 0;
  $r{totalLayers} = $total // 0;

  # temperatures, fan, speed
  for my $x (['extruder', 'nozzle'], ['heater_bed', 'bed']) {
    my ($o, $pre) = @$x;
    my $h = $st->{$o};
    next if(ref($h) ne 'HASH');
    $r{"${pre}Temp"}   = Moonraker_round1($h->{temperature});
    $r{"${pre}Target"} = defined($h->{target}) ? int($h->{target} + 0.5) : undef;
    $r{"${pre}Power"}  = Moonraker_pct($h->{power});
  }
  $r{fanPart}      = Moonraker_pct($st->{fan}{speed}) if(ref($st->{fan}) eq 'HASH');
  $r{speedPercent} = Moonraker_pct($st->{gcode_move}{speed_factor});
  $r{flowPercent}  = Moonraker_pct($st->{gcode_move}{extrude_factor});
  if(defined(my $ha = $st->{toolhead}{homed_axes})) {
    $r{homedAxes} = $ha eq '' ? 'none' : $ha;
  }
  $r{idleState} = $st->{idle_timeout}{state};

  for my $o (@{$hash->{helper}{sensors} // []}) {
    my $s = $st->{$o};
    next if(ref($s) ne 'HASH');
    my ($sn) = $o =~ m/ (\S+)$/;
    my $rn = $sn eq 'filament' ? 'filamentSensor' : "filamentSensor_$sn";
    $r{$rn} = !$s->{enabled} ? 'disabled' : ($s->{filament_detected} ? 'detected' : 'empty');
  }
  for my $o (@{$hash->{helper}{temps} // []}) {
    my ($tn) = $o =~ m/ (\S+)$/;
    $r{"temp_$tn"} = Moonraker_round1($st->{$o}{temperature}) if(ref($st->{$o}) eq 'HASH');
  }

  my $dm = $st->{display_status}{message};
  $r{displayMessage} = (defined($dm) && $dm ne '') ? $dm : '-';
  my $pm = $ps->{message};
  $r{printMessage} = (defined($pm) && $pm ne '') ? $pm : '-' if(exists($ps->{message}));

  if(AttrVal($name, 'hostReadings', 1)) {
    my $hs = $hash->{helper}{host} // {};
    $r{hostCpuTemp}  = Moonraker_round1($hs->{cpuTemp});
    $r{hostCpuUsage} = defined($hs->{cpu}) ? int($hs->{cpu} + 0.5) : undef;
  }

  # end of a job
  my $oldGs = ReadingsVal($name, 'printState', '');
  my $ended = (Moonraker_isActive($oldGs) && $gs =~ m/^(complete|cancelled|error)$/) ? 1 : 0;
  if($ended) {
    $r{lastPrintName}     = $r{printName};
    $r{lastPrintResult}   = $gs;
    $r{lastPrintDuration} = $r{printDuration};
    $r{lastPrintEnd}      = strftime("%Y-%m-%d %H:%M:%S", localtime());
  }
  delete($hash->{helper}{startTs}) if(!$active);

  # state
  my $state;
  if(!Moonraker_isConnected($hash))  { $state = 'disconnected'; }
  elsif($ks ne 'ready')              { $state = "klippy $ks"; }
  elsif($gs eq 'printing')           { $state = "printing $prog%"; }
  elsif($gs eq 'paused')             { $state = "paused $prog%"; }
  else                               { $state = $gs eq '' ? 'unknown' : $gs; }
  $r{state} = $state;

  readingsBeginUpdate($hash);
  for my $k (sort keys %r) {
    next if(!defined($r{$k}));
    readingsBulkUpdateIfChanged($hash, $k, Moonraker_bytes($r{$k}));
  }
  readingsEndUpdate($hash, 1);

  Moonraker_Snapshot($hash) if($ended && AttrVal($name, 'snapshotOnFinish', 0));
}

sub Moonraker_Tick {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  my $now  = gettimeofday();
  InternalTimer($now + 5, \&Moonraker_Tick, $hash, 0);
  return if(IsDisabled($name));

  my $c = $hash->{helper}{conn} // '';
  if($c ne 'connected') {
    # connect failed before DevIo registered a reconnect (e.g. name resolution)
    if($c eq '' && !DevIo_IsOpen($hash) &&
       !exists($readyfnlist{"$name.$hash->{DeviceName}"}) &&
       $now - ($hash->{helper}{lastOpen} // 0) > 60) {
      Moonraker_Open($hash, 1);
    }
    return;
  }

  my $idle = $now - ($hash->{helper}{lastRx} // $now);
  if($idle > 90) {
    Moonraker_Drop($hash, 'no data for 90 s');
    return;
  }
  if($idle > 30 && $now - ($hash->{helper}{lastPing} // 0) > 30) {
    DevIo_Ping($hash);
    $hash->{helper}{lastPing} = $now;
  }

  my $pend = $hash->{helper}{pending};
  for my $id (keys %$pend) {
    delete($pend->{$id}) if($now - $pend->{$id}{t} > 120);
  }

  if(!$hash->{helper}{subscribed}) {
    Moonraker_ServerInfo($hash) if($now - ($hash->{helper}{lastInfo} // 0) > 30);
    return;
  }

  my $gs = $hash->{helper}{st}{print_stats}{state} // '';
  if(Moonraker_isActive($gs)) {
    Moonraker_Call($hash, 'printer.objects.query', { objects => { gcode_move => ['gcode_position'] } }, sub {
      my ($h, $r) = @_;
      my $gp = ref($r) eq 'HASH' ? $r->{status}{gcode_move}{gcode_position} : undef;
      $h->{helper}{posZ} = $gp->[2] if(ref($gp) eq 'ARRAY');
    });
    my $si = AttrVal($name, 'snapshotInterval', 0);
    Moonraker_Snapshot($hash)
      if($si =~ m/^\d+$/ && $si > 0 && $now - ($hash->{helper}{lastSnap} // 0) >= $si);
  }
  Moonraker_ScheduleUpdate($hash, 0);
}

##############################################################################
# set / get / attr
##############################################################################
sub Moonraker_Set {
  my ($hash, $name, $cmd, @args) = @_;
  return "\"set $name\" needs at least one argument" if(!defined($cmd));

  my $mb = $hash->{helper}{maxBed}    // 100;
  my $mn = $hash->{helper}{maxNozzle} // 260;
  my @macros = @{$hash->{helper}{macros} // []};
  my $list =
    "pause:noArg resume:noArg cancel:noArg emergencyStop:noArg ".
    "bedTemp:slider,0,1,$mb nozzleTemp:slider,0,1,$mn fanPart:slider,0,10,100 ".
    "speedPercent:slider,10,5,300 flowPercent:slider,50,1,150 ".
    "home:noArg motorsOff:noArg gcode:textField-long ".
    (@macros ? "macro:".join(',', @macros)." " : "").
    "startPrint firmwareRestart:noArg restart:noArg refresh:noArg reconnect:noArg ".
    "snapshot:noArg snapshotAuth apiKey";

  my $arg  = $args[0];
  my $gs   = $hash->{helper}{st}{print_stats}{state} // '';
  my $busy = Moonraker_isActive($gs);

  if($cmd eq 'pause') {
    return "$name: no print running ($gs)" if($gs ne 'printing');
    return Moonraker_Call($hash, 'printer.print.pause');

  } elsif($cmd eq 'resume') {
    return "$name: print is not paused ($gs)" if($gs ne 'paused');
    return Moonraker_Call($hash, 'printer.print.resume');

  } elsif($cmd eq 'cancel') {
    return "$name: no print running ($gs)" if(!$busy);
    return Moonraker_Call($hash, 'printer.print.cancel');

  } elsif($cmd eq 'emergencyStop') {
    return Moonraker_Call($hash, 'printer.emergency_stop');

  } elsif($cmd eq 'bedTemp' || $cmd eq 'nozzleTemp') {
    my $max = $cmd eq 'bedTemp' ? $mb : $mn;
    return "usage: set $name $cmd <0-$max>"
      if(!defined($arg) || $arg !~ m/^\d+$/ || $arg > $max);
    return Moonraker_Gcode($hash, ($cmd eq 'bedTemp' ? 'M140' : 'M104')." S$arg");

  } elsif($cmd eq 'fanPart') {
    return "usage: set $name fanPart <0-100>"
      if(!defined($arg) || $arg !~ m/^\d+$/ || $arg > 100);
    return Moonraker_Gcode($hash, $arg == 0 ? 'M107' : 'M106 S'.int($arg * 255 / 100 + 0.5));

  } elsif($cmd eq 'speedPercent' || $cmd eq 'flowPercent') {
    my ($min, $max) = $cmd eq 'speedPercent' ? (10, 300) : (50, 150);
    return "usage: set $name $cmd <$min-$max>"
      if(!defined($arg) || $arg !~ m/^\d+$/ || $arg < $min || $arg > $max);
    return Moonraker_Gcode($hash, ($cmd eq 'speedPercent' ? 'M220' : 'M221')." S$arg");

  } elsif($cmd eq 'home' || $cmd eq 'motorsOff') {
    return "$name: printer is busy ($gs), $cmd refused" if($busy);
    return Moonraker_Gcode($hash, $cmd eq 'home' ? 'G28' : 'M84');

  } elsif($cmd eq 'gcode') {
    return "usage: set $name gcode <G-code>, separate lines with \\n" if(!@args);
    my $g = join(' ', @args);
    $g =~ s/\\n/\n/g;
    return Moonraker_Gcode($hash, $g);

  } elsif($cmd eq 'macro') {
    return "usage: set $name macro <".join('|', @macros).">"
      if(!defined($arg) || !grep { $_ eq $arg } @macros);
    return Moonraker_Gcode($hash, $arg);

  } elsif($cmd eq 'startPrint') {
    return "usage: set $name startPrint <file in gcodes, e.g. folder/part.gcode>" if(!defined($arg));
    return "$name: printer is busy ($gs), startPrint refused" if($busy);
    return Moonraker_Call($hash, 'printer.print.start', { filename => join(' ', @args) });

  } elsif($cmd eq 'firmwareRestart') {
    return Moonraker_Call($hash, 'printer.firmware_restart');

  } elsif($cmd eq 'restart') {
    return Moonraker_Call($hash, 'printer.restart');

  } elsif($cmd eq 'refresh') {
    return Moonraker_Subscribe($hash);

  } elsif($cmd eq 'reconnect') {
    Moonraker_Connect($hash);
    return undef;

  } elsif($cmd eq 'snapshot') {
    return Moonraker_Snapshot($hash);

  } elsif($cmd eq 'snapshotAuth') {
    return "usage: set $name snapshotAuth <user:password>|<base64>|-" if(!defined($arg));
    if($arg eq '-') {
      setKeyValue(Moonraker_secretKey($name, 'snapshotAuth'), undef);
    } else {
      my $v = $arg =~ m/:/ ? MIME::Base64::encode_base64($arg, '') : $arg;
      return "$name: invalid value" if($v !~ m,^[A-Za-z0-9+/=]+$,);
      Moonraker_storeSecret($hash, 'snapshotAuth', $v);
    }
    return (undef, 1);          # no set event: it would contain the password

  } elsif($cmd eq 'apiKey') {
    return "usage: set $name apiKey <key>|-" if(!defined($arg));
    if($arg eq '-') {
      setKeyValue(Moonraker_secretKey($name, 'apiKey'), undef);
    } else {
      Moonraker_storeSecret($hash, 'apiKey', $arg);
    }
    Moonraker_Connect($hash);
    return (undef, 1);
  }

  return "Unknown argument $cmd, choose one of $list";
}

sub Moonraker_Get {
  my ($hash, $name, $cmd, @args) = @_;
  my $list = "status:noArg metadata:noArg";
  return "\"get $name\" needs at least one argument" if(!defined($cmd));

  if($cmd eq 'status' || $cmd eq 'metadata') {
    my $d = $cmd eq 'status' ? $hash->{helper}{st} : $hash->{helper}{meta};
    return "JSON::PP missing" if(!eval { require JSON::PP; 1 });
    return Moonraker_bytes(JSON::PP->new->pretty(1)->canonical(1)->encode($d // {}));
  }
  return "Unknown argument $cmd, choose one of $list";
}

sub Moonraker_Attr {
  my ($type, $name, $attrName, $attrVal) = @_;
  my $hash = $defs{$name};

  if($attrName eq 'disable') {
    if($type eq 'set' && $attrVal) {
      Moonraker_Close($hash);
      readingsSingleUpdate($hash, 'state', 'disabled', 1);
    } elsif($init_done) {
      InternalTimer(gettimeofday() + 1, \&Moonraker_Connect, $hash, 0);
    }
  } elsif($type eq 'set' && $attrName eq 'updateInterval') {
    return "updateInterval must be 1 to 300 seconds" if($attrVal !~ m/^\d+$/ || $attrVal < 1 || $attrVal > 300);
  } elsif($type eq 'set' && $attrName eq 'snapshotInterval') {
    return "snapshotInterval must be a number of seconds (0 or at least 10)"
      if($attrVal !~ m/^\d+$/ || ($attrVal > 0 && $attrVal < 10));
  } elsif($type eq 'set' && $attrName eq 'snapshotUrl') {
    return "snapshotUrl must start with http:// or https://" if($attrVal !~ m,^https?://,);
  }
  return undef;
}

##############################################################################
# camera snapshot (any HTTP URL that returns a JPEG)
##############################################################################
sub Moonraker_snapshotFile {
  my ($hash) = @_;
  my $dir = AttrVal($hash->{NAME}, 'snapshotPath',
                    AttrVal('global', 'modpath', '.').'/www/snapshots');
  $dir =~ s,/+$,,;
  return "$dir/$hash->{NAME}.jpg";
}

sub Moonraker_Snapshot {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  my $url  = AttrVal($name, 'snapshotUrl', $hash->{WEBCAM_SNAPSHOT} // '');
  return "$name: no camera: set the attribute snapshotUrl or add a webcam in Moonraker" if($url eq '');
  return undef if($hash->{helper}{snapBusy} && time() - $hash->{helper}{snapBusy} < 30);

  $hash->{helper}{snapBusy} = time();
  $hash->{helper}{lastSnap} = gettimeofday();
  my $auth = Moonraker_readSecret($hash, 'snapshotAuth');
  HttpUtils_NonblockingGet({
    url      => $url,
    timeout  => 20,
    noshutdown => 1,
    header   => defined($auth) ? "Authorization: Basic $auth" : '',
    hash     => $hash,
    callback => \&Moonraker_SnapshotDone,
  });
  return undef;
}

sub Moonraker_SnapshotDone {
  my ($param, $err, $data) = @_;
  my $hash = $param->{hash};
  my $name = $hash->{NAME};
  delete($hash->{helper}{snapBusy});

  my $state;
  if($err) {
    $state = "error: $err";
  } elsif(($param->{code} // 0) != 200) {
    $state = "error: HTTP ".($param->{code} // '?');
  } elsif(!defined($data) || length($data) < 100 || substr($data, 0, 2) ne "\xFF\xD8") {
    $state = 'error: no JPEG received';
  } else {
    my $f = Moonraker_snapshotFile($hash);
    my ($dir) = $f =~ m,^(.*)/,;
    mkdir($dir) if(defined($dir) && !-d $dir);
    my $fh;
    if(open($fh, '>:raw', "$f.tmp")) {
      print $fh $data;
      close($fh);
      rename("$f.tmp", $f);
      readingsBeginUpdate($hash);
      readingsBulkUpdate($hash, 'snapshotFile', $f);
      readingsBulkUpdate($hash, 'snapshotSize', length($data));
      readingsBulkUpdate($hash, 'snapshotTime', strftime("%Y-%m-%d %H:%M:%S", localtime()));
      readingsBulkUpdate($hash, 'snapshotState', 'ok');
      readingsEndUpdate($hash, 1);
      return;
    }
    $state = "error: cannot write $f: $!";
  }
  Log3 $name, 3, "$name: snapshot $state";
  readingsSingleUpdate($hash, 'snapshotState', $state, 1);
}

sub Moonraker_DetailFn {
  my ($FW_wname, $d, $room, $pageHash) = @_;
  my $hash = $defs{$d};
  return '' if(!$hash);
  my $f = ReadingsVal($d, 'snapshotFile', '');
  my $www = AttrVal('global', 'modpath', '.').'/www/';
  return '' if($f eq '' || !-r $f || index($f, $www) != 0);
  my $rel = substr($f, length($www));
  my $t = time();
  return "<div style='margin:8px 0'><img src='$main::FW_ME/$rel?nocache=$t' ".
         "alt='Snapshot $d' style='max-width:640px;width:100%;border-radius:6px'></div>";
}

1;

=pod
=item device
=item summary    Klipper 3D printer via Moonraker (websocket, status, control, camera snapshot)
=item summary_DE Klipper-3D-Drucker &uuml;ber Moonraker (Websocket, Status, Steuerung, Kamera-Snapshot)
=begin html

<a id="Moonraker"></a>
<h3>Moonraker</h3>
<ul>
  Connects FHEM to a Klipper 3D printer through the Moonraker API (websocket,
  default port 7125). Moonraker pushes the status, no polling is needed.
  Remaining time, end time and layer numbers are calculated from the slicer
  metadata of the printed file. Optionally a camera picture is saved from any
  HTTP URL that returns a JPEG (e.g. an IP camera).<br>
  If Moonraker requires authorization for the FHEM host, store an API key with
  <code>set apiKey</code>.<br>
  Perl modules required: JSON or JSON::PP.<br><br>

  <a id="Moonraker-define"></a>
  <b>Define</b>
  <ul>
    <code>define &lt;name&gt; Moonraker &lt;IP|hostname&gt;[:&lt;port&gt;]</code><br>
    Example: <code>define Printer Moonraker 192.168.1.50</code>
  </ul><br>

  <a id="Moonraker-set"></a>
  <b>Set</b>
  <ul>
    <li><b>pause</b>, <b>resume</b>, <b>cancel</b> &ndash; control the current print job</li>
    <li><b>emergencyStop</b> &ndash; Klipper emergency stop (M112), needs firmwareRestart afterwards</li>
    <li><b>bedTemp</b>, <b>nozzleTemp</b> &lt;&deg;C&gt; &ndash; target temperatures (limits from printer.cfg)</li>
    <li><b>fanPart</b> &lt;0-100&gt; &ndash; part cooling fan in percent</li>
    <li><b>speedPercent</b> &lt;10-300&gt;, <b>flowPercent</b> &lt;50-150&gt; &ndash; speed and flow factor (M220/M221)</li>
    <li><b>home</b>, <b>motorsOff</b> &ndash; G28 / M84 (refused while printing)</li>
    <li><b>gcode</b> &lt;G-code&gt; &ndash; send G-code, separate lines with <code>\n</code></li>
    <li><b>macro</b> &lt;name&gt; &ndash; run a gcode_macro (macros starting with _ are hidden)</li>
    <li><b>startPrint</b> &lt;file&gt; &ndash; start a file from the gcodes folder</li>
    <li><b>firmwareRestart</b>, <b>restart</b> &ndash; Klipper FIRMWARE_RESTART / RESTART</li>
    <li><b>refresh</b> &ndash; subscribe again (full status)</li>
    <li><b>reconnect</b> &ndash; reconnect to Moonraker</li>
    <li><b>snapshot</b> &ndash; save the picture from <code>snapshotUrl</code> to
        <code>www/snapshots/&lt;name&gt;.jpg</code></li>
    <li><b>snapshotAuth</b> &lt;user:password&gt;|&lt;base64&gt;|- &ndash; HTTP basic
        authentication for the camera, stored with setKeyValue (- deletes)</li>
    <li><b>apiKey</b> &lt;key&gt;|- &ndash; Moonraker API key, stored with setKeyValue (- deletes)</li>
  </ul><br>

  <a id="Moonraker-get"></a>
  <b>Get</b>
  <ul>
    <li><b>status</b> &ndash; subscribed printer status as JSON</li>
    <li><b>metadata</b> &ndash; slicer metadata of the current file as JSON</li>
  </ul><br>

  <a id="Moonraker-attr"></a>
  <b>Attributes</b>
  <ul>
    <li><b>disable</b> 0|1</li>
    <li><b>updateInterval</b> &lt;s&gt; &ndash; readings are updated at most every n seconds,
        state changes immediately (default 5)</li>
    <li><b>hostReadings</b> 1|0 &ndash; CPU temperature and load of the Moonraker host (default 1)</li>
    <li><b>snapshotUrl</b> &ndash; HTTP URL of a JPEG picture. Without it the first webcam
        configured in Moonraker is used (Internal <code>WEBCAM_SNAPSHOT</code>).</li>
    <li><b>snapshotPath</b> &ndash; directory for snapshots (default www/snapshots)</li>
    <li><b>snapshotInterval</b> &lt;s&gt; &ndash; save a snapshot every n seconds while printing (0 = off)</li>
    <li><b>snapshotOnFinish</b> 0|1 &ndash; save a snapshot when a print ends</li>
    <li><a href="#readingFnAttributes">readingFnAttributes</a></li>
  </ul><br>

  <a id="Moonraker-readings"></a>
  <b>Readings</b>
  <ul>
    <li><b>state</b> &ndash; printing 47%, paused 47%, standby, complete, cancelled, error, klippy &lt;state&gt;, disconnected</li>
    <li><b>printState</b> &ndash; Klipper print_stats state (standby, printing, paused, complete, cancelled, error)</li>
    <li><b>klippyState</b>, <b>klippyMessage</b>, <b>connection</b></li>
    <li><b>progress</b> (%), <b>layer</b>, <b>totalLayers</b>, <b>remainingTime</b> (min),
        <b>remainingTimeHHMM</b>, <b>endTime</b>, <b>estimatedTime</b> (min, slicer),
        <b>startTime</b>, <b>printDuration</b> (min, without heating and pauses)</li>
    <li><b>printName</b>, <b>gcodeFile</b>, <b>filamentUsed</b> (m), <b>filamentWeight</b> (g, slicer)</li>
    <li><b>nozzleTemp</b>, <b>nozzleTarget</b>, <b>nozzlePower</b>, <b>bedTemp</b>, <b>bedTarget</b>,
        <b>bedPower</b>, <b>fanPart</b>, <b>speedPercent</b>, <b>flowPercent</b>, <b>temp_&lt;sensor&gt;</b></li>
    <li><b>filamentSensor</b> &ndash; detected, empty, disabled</li>
    <li><b>homedAxes</b>, <b>idleState</b>, <b>displayMessage</b>, <b>printMessage</b>, <b>lastGcodeError</b>, <b>lastError</b></li>
    <li><b>lastPrintName</b>, <b>lastPrintResult</b>, <b>lastPrintDuration</b>, <b>lastPrintEnd</b></li>
    <li><b>hostCpuTemp</b>, <b>hostCpuUsage</b>, <b>snapshotFile</b>, <b>snapshotState</b>, <b>snapshotTime</b></li>
  </ul>
  Without <code>SET_PRINT_STATS_INFO</code> in the slicer G-code the layer is calculated
  from the Z position (sampled every 5 s), which is an approximation.
</ul>

=end html

=begin html_DE

<a id="Moonraker"></a>
<h3>Moonraker</h3>
<ul>
  Bindet einen Klipper-3D-Drucker &uuml;ber die Moonraker-API (Websocket, Standardport 7125)
  an FHEM an. Moonraker schickt den Status selbst, es wird nicht abgefragt. Restzeit,
  Endzeit und Schicht werden aus den Slicer-Metadaten der gedruckten Datei berechnet.
  Optional wird ein Kamerabild von einer beliebigen HTTP-Adresse (JPEG, z. B. IP-Kamera)
  gespeichert; ohne Attribut <code>snapshotUrl</code> die erste in Moonraker eingetragene Webcam.<br>
  Verlangt Moonraker eine Anmeldung f&uuml;r den FHEM-Rechner, mit <code>set apiKey</code>
  einen API-Key hinterlegen.<br><br>

  <a id="Moonraker-define"></a>
  <b>Define</b>
  <ul>
    <code>define &lt;name&gt; Moonraker &lt;IP|Hostname&gt;[:&lt;Port&gt;]</code><br>
    Beispiel: <code>define Drucker Moonraker 192.168.1.50</code>
  </ul><br>

  <a id="Moonraker-set"></a>
  <b>Set</b>
  <ul>
    <li><b>pause</b>, <b>resume</b>, <b>cancel</b> &ndash; laufenden Druck pausieren, fortsetzen, abbrechen</li>
    <li><b>emergencyStop</b> &ndash; Not-Aus (M112), danach firmwareRestart n&ouml;tig</li>
    <li><b>bedTemp</b>, <b>nozzleTemp</b> &lt;&deg;C&gt; &ndash; Solltemperaturen (Grenzen aus printer.cfg)</li>
    <li><b>fanPart</b> &lt;0-100&gt; &ndash; Bauteill&uuml;fter in Prozent</li>
    <li><b>speedPercent</b>, <b>flowPercent</b> &ndash; Geschwindigkeits- und Flussfaktor (M220/M221)</li>
    <li><b>home</b>, <b>motorsOff</b> &ndash; G28 / M84 (nicht w&auml;hrend eines Drucks)</li>
    <li><b>gcode</b> &lt;G-Code&gt; &ndash; G-Code senden, Zeilen mit <code>\n</code> trennen</li>
    <li><b>macro</b> &lt;Name&gt; &ndash; gcode_macro ausf&uuml;hren (Makros mit _ werden nicht angeboten)</li>
    <li><b>startPrint</b> &lt;Datei&gt; &ndash; Datei aus dem gcodes-Ordner drucken</li>
    <li><b>firmwareRestart</b>, <b>restart</b> &ndash; Klipper FIRMWARE_RESTART / RESTART</li>
    <li><b>refresh</b>, <b>reconnect</b></li>
    <li><b>snapshot</b> &ndash; Bild von <code>snapshotUrl</code> nach <code>www/snapshots/&lt;Name&gt;.jpg</code></li>
    <li><b>snapshotAuth</b> &lt;Benutzer:Passwort&gt;|&lt;Base64&gt;|- &ndash; Kamera-Anmeldung (Basic),
        per setKeyValue gespeichert</li>
    <li><b>apiKey</b> &lt;Key&gt;|- &ndash; Moonraker-API-Key, per setKeyValue gespeichert</li>
  </ul><br>

  <a id="Moonraker-get"></a>
  <b>Get</b>
  <ul>
    <li><b>status</b>, <b>metadata</b> &ndash; Druckerstatus bzw. Slicer-Metadaten als JSON</li>
  </ul><br>

  <a id="Moonraker-attr"></a>
  <b>Attribute</b>
  <ul>
    <li><b>disable</b>, <b>updateInterval</b> (Readings h&ouml;chstens alle n Sekunden, Statuswechsel sofort, Standard 5),
        <b>hostReadings</b>, <b>snapshotUrl</b>, <b>snapshotPath</b>, <b>snapshotInterval</b>, <b>snapshotOnFinish</b></li>
  </ul><br>
  Readings wie in der englischen Beschreibung. Ohne <code>SET_PRINT_STATS_INFO</code> im
  G-Code des Slicers wird die Schicht aus der Z-H&ouml;he gesch&auml;tzt (alle 5 s).
</ul>

=end html_DE

=cut
