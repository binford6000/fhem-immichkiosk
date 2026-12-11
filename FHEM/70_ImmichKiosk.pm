# $Id: 70_ImmichKiosk.pm 42 2026-12-11 11:18:36Z binford6000 $
##############################################################################
# 70_ImmichKiosk.pm
# Controls immich-kiosk (https://github.com/damongolding/immich-kiosk) from FHEM
# Note: this module is developed with LLM assistance.
#
# Copyright (C) 2026 binford6000
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program. If not, see <https://www.gnu.org/licenses/>.
##############################################################################
package main;
use strict;
use warnings;
use HttpUtils;
use JSON::PP ();
use Encode qw(encode decode);
my $IK_VERSION = "0.8.1";
# raw Immich album lists per device (kept outside the device hash to keep "list" readable)
my %IK_RAW;
# raw Immich people lists per device (named, incl. hidden)
my %IK_PEOPLE;
my %IK_SPECIAL = map { $_ => 1 } qw(all owned shared favorites);
# commands not available while the kiosk offline mode is active
my %IK_ONLINE_ONLY = map { $_ => 1 } qw(album nextAlbum prevAlbum addToFavorites removeFromFavorites rating clearRating);
my %IK_JS = (
  nextImage      => "document.querySelector('.navigation--next-asset')?.click();",
  prevImage      => "document.querySelector('.navigation--prev-asset')?.click();",
  addToFavorites      => "document.querySelector('.more-info--like-asset:not(.is-liked):not([disabled])')?.click();",
  removeFromFavorites => "document.querySelector('.more-info--like-asset.is-liked:not([disabled])')?.click();",
  clearRating         => "document.querySelector('.more-info--rating .clear-rating')?.click();",
);
# default webCmd without / with Fully control
my $IK_WEBCMD      = "album";
my $IK_WEBCMD_FULL = "album:prevImage:nextImage:addToFavorites";
my $IK_CMDICON     = "prevImage:rc_PREVIOUS nextImage:rc_NEXT addToFavorites:scene_making_love_clean";
sub ImmichKiosk_Initialize {
  my ($hash) = @_;
  $hash->{DefFn}    = "ImmichKiosk_Define";
  $hash->{UndefFn}  = "ImmichKiosk_Undef";
  $hash->{DeleteFn} = "ImmichKiosk_Delete";
  $hash->{RenameFn} = "ImmichKiosk_Rename";
  $hash->{SetFn}    = "ImmichKiosk_Set";
  $hash->{GetFn}    = "ImmichKiosk_Get";
  $hash->{AttrFn}   = "ImmichKiosk_Attr";
  $hash->{NotifyFn} = "ImmichKiosk_Notify";
  $hash->{AttrList} = "disable:0,1 imageDuration imageBuffer layout:single,portrait,landscape,splitview,splitview-landscape splitviewSource:same,random showProgressBar:0,1 progressBarPosition:top,bottom transition:none,fade,cross-fade,slide-up,slide-right,slide-down,slide-left,slide-random,push-up,push-right,push-down,push-left,push-random "
                    . "rotationExclude:textField-long rotationMax rotationRetry progressInterval "
                    . "albumOrder:textField-long albumExclude:textField-long virtualAlbums:textField-long albumLabels:textField-long excludePeople:textField-long "
                    . "albumRefreshInterval urlParams fullyUrl offlineAlbum logEntryPrefix " . $readingFnAttributes;
  # reload: VERSION of existing devices is otherwise only set in define
  $_->{VERSION} = $IK_VERSION for (grep { ($_->{TYPE} // "") eq "ImmichKiosk" } values %defs);
  return;
}
##############################################################################
# Define / Undef / Delete / Rename / Notify
##############################################################################
sub ImmichKiosk_Define {
  my ($hash, $def) = @_;
  my @a = split(/\s+/, $def);
  return "Usage: define <name> ImmichKiosk <immich-url> <kiosk-url>" if (@a != 4);
  return "immich-url '$a[2]' must start with http:// or https://" if ($a[2] !~ m{^https?://[^/\s]+});
  return "kiosk-url '$a[3]' must start with http:// or https://" if ($a[3] !~ m{^https?://[^/\s]+});
  $hash->{IMMICH_URL} = $a[2] =~ s{/+$}{}r;
  $hash->{KIOSK_URL}  = $a[3];
  $hash->{VERSION}    = $IK_VERSION;
  $hash->{NOTIFYDEV}  = "global";
  readingsSingleUpdate($hash, "state", "defined", 0) if (!defined(ReadingsVal($a[0], "state", undef)));
  # only a new device (not loaded from fhem.cfg, not modify/DEF change): set default attributes
  if ($init_done && !defined($hash->{OLDDEF})) {
    CommandAttr(undef, "$a[0] room ImmichKiosk") if (!AttrVal($a[0], "room", undef));
    CommandAttr(undef, "$a[0] webCmd $IK_WEBCMD") if (!AttrVal($a[0], "webCmd", undef));
    CommandAttr(undef, "$a[0] cmdIcon $IK_CMDICON") if (!AttrVal($a[0], "cmdIcon", undef));
    CommandAttr(undef, "$a[0] icon tablet") if (!AttrVal($a[0], "icon", undef));
  }
  ImmichKiosk_Startup($hash) if ($init_done);
  return;
}
sub ImmichKiosk_Undef {
  my ($hash, $name) = @_;
  RemoveInternalTimer($hash);
  delete($IK_RAW{$name});
  delete($IK_PEOPLE{$name});
  return;
}
sub ImmichKiosk_Delete {
  my ($hash, $name) = @_;
  # remove all secrets of this device from the KeyValueStore
  setKeyValue("ImmichKiosk_${name}_$_", undef) for (qw(apiKey kioskPassword fullyPassword));
  return;
}
sub ImmichKiosk_Rename {
  my ($new, $old) = @_;
  $IK_RAW{$new}    = delete($IK_RAW{$old});
  $IK_PEOPLE{$new} = delete($IK_PEOPLE{$old});
  # move secrets to the new device name
  for my $k (qw(apiKey kioskPassword fullyPassword)) {
    my ($err, $val) = getKeyValue("ImmichKiosk_${old}_$k");
    next if ($err || !defined($val));
    setKeyValue("ImmichKiosk_${new}_$k", $val);
    setKeyValue("ImmichKiosk_${old}_$k", undef);
  }
  return;
}
sub ImmichKiosk_Notify {
  my ($hash, $dev) = @_;
  return if ($dev->{NAME} ne "global");
  my $events = deviceEvents($dev, 1);
  return if (!$events);
  ImmichKiosk_Startup($hash) if (grep { /^(INITIALIZED|REREADCFG)$/ } @{$events});
  return;
}
sub ImmichKiosk_Startup {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  return if (IsDisabled($name));
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "startup, rotation " . ReadingsVal($name, "rotation", "off"));
  # leave state "disabled" after the attribute was removed
  readingsSingleUpdate($hash, "state", ImmichKiosk_IsOffline($name) ? "offline" : ReadingsVal($name, "album", "defined"), 1)
    if (ReadingsVal($name, "state", "") eq "disabled");
  # obsolete readings: rotationSlides (0.5.0, identical to albumSlides), albumPictures (0.5.4, now albumImages)
  for my $r (qw(rotationSlides albumPictures)) {
    readingsDelete($hash, $r) if (defined(ReadingsVal($name, $r, undef)));
  }
  ImmichKiosk_StartTimers($hash);
  ImmichKiosk_LoadAlbums($hash);
  # continue a running rotation after restart; needs no Immich access while the current album is running
  if (ReadingsVal($name, "rotation", "off") eq "on") {
    my $ts = ReadingsNum($name, ".rotationUntilTs", 0);
    if ($ts > time() + 5) {
      ImmichKiosk_RotateAt($hash, $ts);
      Log3($name, 3, ImmichKiosk_LogPrefix($name) . "rotation resumed until " . FmtDateTime($ts));
    }
    else {
      # expired: next album (includes reread and retry timer)
      ImmichKiosk_Rotate($hash, "next");
      return;
    }
  }
  ImmichKiosk_Reread($hash);
  return;
}
sub ImmichKiosk_StartTimers {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  RemoveInternalTimer($hash, "ImmichKiosk_RefreshTimer");
  RemoveInternalTimer($hash, "ImmichKiosk_ProgressTimer");
  return if (IsDisabled($name));
  my $ri = AttrVal($name, "albumRefreshInterval", 86400);
  InternalTimer(gettimeofday() + $ri, "ImmichKiosk_RefreshTimer", $hash) if ($ri > 0);
  my $pi = AttrVal($name, "progressInterval", 300);
  InternalTimer(gettimeofday() + $pi, "ImmichKiosk_ProgressTimer", $hash) if ($pi > 0);
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "timers: album refresh " . ($ri > 0 ? "every ${ri}s" : "off") . ", progress " . ($pi > 0 ? "every ${pi}s" : "off"));
  return;
}
sub ImmichKiosk_RefreshTimer {
  my ($hash) = @_;
  my $ri = AttrVal($hash->{NAME}, "albumRefreshInterval", 86400);
  InternalTimer(gettimeofday() + $ri, "ImmichKiosk_RefreshTimer", $hash) if ($ri > 0);
  ImmichKiosk_Reread($hash);
  return;
}
##############################################################################
# Set / Get / Attr
##############################################################################
sub ImmichKiosk_Set {
  my ($hash, $name, $cmd, @args) = @_;
  return "\"set $name\" needs at least one argument" if (!defined($cmd));
  # secrets are never logged
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "set $cmd " . ($cmd =~ /^(apiKey|kioskPassword|fullyPassword)$/ ? (@args ? "***" : "(delete)") : join(" ", @args)))
    if ($cmd ne "?");
  ImmichKiosk_LoadAlbums($hash);
  my @usage = ("album:" . join(",", @{$hash->{helper}{order} // []}), "nextAlbum:noArg", "prevAlbum:noArg",
               "rotation:on,off", "offlineMode:on,off", "reread:noArg", "apiKey", "kioskPassword", "fullyPassword");
  push(@usage, map { "$_:noArg" } sort keys %IK_JS) if (AttrVal($name, "fullyUrl", "") ne "");
  # star rating 1..5 as selection list (only with Fully control)
  push(@usage, "rating:1,2,3,4,5") if (AttrVal($name, "fullyUrl", "") ne "");
  # secrets are always settable, even if the device is disabled
  if ($cmd =~ /^(apiKey|kioskPassword|fullyPassword)$/) {
    my $val = join(" ", @args);
    my $err = ImmichKiosk_SetSecret($hash, $cmd, $val eq "" ? undef : $val);
    return $err if ($err);
    ImmichKiosk_Reread($hash) if ($cmd eq "apiKey" && $val ne "");
    return;
  }
  my $known = grep { (split(/:/, $_))[0] eq $cmd } @usage;
  return "Unknown argument $cmd, choose one of " . join(" ", @usage) if (!$known);
  return "$name is disabled" if (IsDisabled($name) && !($cmd eq "rotation" && ($args[0] // "") eq "off"));
  my $noAlbums = "no albums loaded - check apiKey and reading lastError, then: set $name reread";
  # offline mode: album selection, rotation start and Immich write actions are not possible
  if (ImmichKiosk_IsOffline($name) && ($IK_ONLINE_ONLY{$cmd} || ($cmd eq "rotation" && ($args[0] // "") eq "on"))) {
    return "offline mode is active - $cmd is not available, first: set $name offlineMode off";
  }
  if ($cmd eq "offlineMode") {
    return "usage: set $name offlineMode on|off" if (!@args || $args[0] !~ /^(on|off)$/);
    return ImmichKiosk_Offline($hash, $args[0]);
  }
  if ($cmd eq "album") {
    return "usage: set $name album <name>" if (!@args);
    return $noAlbums if (!%{$hash->{helper}{albums} // {}});
    # labels contain spaces: use all arguments
    my ($album, $err) = ImmichKiosk_ResolveAlbum($hash, join(" ", @args));
    return $err if ($err);
    return ImmichKiosk_SelectAlbum($hash, $album, 0);
  }
  if ($cmd eq "nextAlbum" || $cmd eq "prevAlbum") {
    my $dir = $cmd eq "nextAlbum" ? 1 : -1;
    # rotation active: step within rotation instead of stopping it
    if (ReadingsVal($name, "rotation", "off") eq "on") {
      ImmichKiosk_Rotate($hash, $dir > 0 ? "next" : "prev");
      return;
    }
    my @l = @{$hash->{helper}{order} // []};
    return $noAlbums if (!@l);
    my $cur = ReadingsVal($name, "album", "");
    my ($i) = grep { $l[$_] eq $cur } 0 .. $#l;
    # unknown current album: next -> first, prev -> last
    $i = $dir > 0 ? -1 : 0 if (!defined($i));
    return ImmichKiosk_SelectAlbum($hash, $l[($i + $dir) % @l], 0);
  }
  if ($cmd eq "rotation") {
    return "usage: set $name rotation on|off" if (!@args || $args[0] !~ /^(on|off)$/);
    # explicit rotation off: do not resume it after offline mode
    readingsDelete($hash, ".offlineRotation") if ($args[0] eq "off");
    ImmichKiosk_Rotate($hash, $args[0] eq "on" ? "start" : "stop");
    return;
  }
  if ($cmd eq "reread") {
    return ImmichKiosk_Reread($hash);
  }
  if ($cmd eq "rating") {
    my $r = $args[0] // "";
    return "usage: set $name rating 1|2|3|4|5" if ($r !~ /^[1-5]$/);
    # star index in the kiosk DOM is 0-based, the rating sent to Immich is index+1
    my $i = $r - 1;
    readingsSingleUpdate($hash, "lastCommand", "rating $r", 1);
    return ImmichKiosk_Fully($hash, "injectJavascript",
      { code => "document.querySelector('.more-info--rating .rating-star-container[data-star-index=\"$i\"]')?.click();" });
  }
  if ($IK_JS{$cmd}) {
    readingsSingleUpdate($hash, "lastCommand", $cmd, 1);
    return ImmichKiosk_Fully($hash, "injectJavascript", { code => $IK_JS{$cmd} });
  }
  return;
}
sub ImmichKiosk_Get {
  my ($hash, $name, $cmd, @args) = @_;
  return "\"get $name\" needs at least one argument" if (!defined($cmd));
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "get $cmd") if ($cmd ne "?");
  if ($cmd eq "albums") {
    ImmichKiosk_LoadAlbums($hash);
    my $a = $hash->{helper}{albums} // {};
    return "no albums loaded - check apiKey and reading lastError, then: set $name reread" if (!%{$a});
    my $ret = sprintf("%-25s %7s  %s\n", "Album", "Assets", "ID(s)");
    for my $n (@{$hash->{helper}{order}}) {
      $ret .= sprintf("%-25s %7s  %s\n", $n, $a->{$n}{count} // "-", join(",", @{$a->{$n}{ids}}));
    }
    return $ret;
  }
  if ($cmd eq "people") {
    my $pp = $hash->{helper}{people} // {};
    return "no people loaded - the apiKey needs permission person.read, then: set $name reread" if (!%{$pp});
    my $ret = sprintf("%-25s %-36s  %s\n", "Person", "ID", "");
    $ret .= sprintf("%-25s %-36s  %s\n", $_, $pp->{$_}{id}, $pp->{$_}{hidden} ? "(hidden)" : "") for (sort { lc($a) cmp lc($b) } keys %{$pp});
    $ret =~ s/ +$//mg;
    return $ret;
  }
  return "Unknown argument $cmd, choose one of albums:noArg people:noArg";
}
sub ImmichKiosk_Attr {
  my ($cmd, $name, $attr, $val) = @_;
  my $hash = $defs{$name};
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "attr $cmd $attr" . ($cmd eq "set" ? " $val" : ""));
  if ($cmd eq "set") {
    my %int = (imageDuration => 1, imageBuffer => 0, rotationMax => 0, rotationRetry => 30,
               progressInterval => 0, albumRefreshInterval => 0);
    if (exists($int{$attr})) {
      return "$attr must be an integer >= $int{$attr}" if ($val !~ /^\d+$/ || $val < $int{$attr});
    }
    elsif ($attr eq "fullyUrl") {
      return "$attr must start with http:// or https://" if ($val !~ m{^https?://});
    }
    elsif ($attr eq "offlineAlbum" && $init_done && %{$hash->{helper}{albums} // {}}) {
      # only checked with a loaded album list (not while fhem.cfg is read)
      my (undef, $err) = ImmichKiosk_ResolveAlbum($hash, $val);
      return "$attr: $err" if ($err);
    }
    elsif ($attr eq "albumLabels") {
      for my $def (split(/\s*[,\n]\s*/, $val)) {
        return "invalid entry '$def', expected <album>=<label>,<album>=<label>,..." if ($def !~ /^[^=]+=.+$/);
      }
    }
    elsif ($attr eq "virtualAlbums") {
      for my $def (split(/\s+/, $val)) {
        my $m = (split(/=/, $def, 2))[1] // "";
        # people: @a,@b (any of them) or @a+@b (all together), not mixed with albums
        if ($m =~ /[@+]/ && $m !~ /^@[^,+@=]+(?:,@[^,+@=]+)*$/ && $m !~ /^@[^,+@=]+(?:\+@[^,+@=]+)+$/) {
          return "invalid entry '$def': people are written as \@a,\@b (any of them) or \@a+\@b (all together) and cannot be mixed with albums";
        }
        # star rating: exactly one rating:1 .. rating:5, not mixed with albums
        return "invalid entry '$def': star rating is written as rating:1 .. rating:5 and cannot be mixed with albums"
          if ($m =~ /rating:/ && $m !~ /^rating:[1-5]$/);
        return "invalid entry '$def', expected <name>=<album>,<album>,..." if ($def !~ /^[^=,:]+=[^=]+$/);
      }
    }
  }
  # extend / reduce the module's default webCmd; a user-defined webCmd is never touched
  if ($attr eq "fullyUrl" && $init_done) {
    my $wc = AttrVal($name, "webCmd", "");
    CommandAttr(undef, "$name webCmd $IK_WEBCMD_FULL") if ($cmd eq "set" && $wc eq $IK_WEBCMD);
    CommandAttr(undef, "$name webCmd $IK_WEBCMD") if ($cmd eq "del" && $wc eq $IK_WEBCMD_FULL);
  }
  # list-relevant attributes: rebuild with the new value (it is applied after this function returns)
  if ($attr =~ /^(excludePeople|imageDuration|layout|splitviewSource|showProgressBar|progressBarPosition|transition|urlParams|offlineAlbum)$/ && $init_done) {
    # URL-relevant attribute: new URL for the current album (also recalculates albumSlides / albumDuration)
    RemoveInternalTimer($hash, "ImmichKiosk_ReloadCurrent");
    InternalTimer(gettimeofday() + 1, "ImmichKiosk_ReloadCurrent", $hash);
  }
  if ($attr =~ /^(virtualAlbums|albumOrder|albumExclude|albumLabels)$/ && !$IK_RAW{$name} && $init_done) {
    # no Immich data in memory (e.g. after reload 70_ImmichKiosk): reread, the attribute is applied by then
    RemoveInternalTimer($hash, "ImmichKiosk_Reread");
    InternalTimer(gettimeofday() + 1, "ImmichKiosk_Reread", $hash);
  }
  elsif ($attr =~ /^(virtualAlbums|albumOrder|albumExclude|albumLabels)$/ && $IK_RAW{$name}) {
    ImmichKiosk_BuildAlbums($hash, { $attr => $cmd eq "set" ? $val : "" });
    if ($attr eq "virtualAlbums" && $init_done) {
      # the current album may be a changed virtual album
      RemoveInternalTimer($hash, "ImmichKiosk_CurrentChanged");
      InternalTimer(gettimeofday() + 1, "ImmichKiosk_CurrentChanged", $hash);
    }
  }
  elsif ($attr eq "imageBuffer" && $init_done) {
    # recalculate albumSlides / albumDuration with the new value
    RemoveInternalTimer($hash, "ImmichKiosk_StatsRefresh");
    InternalTimer(gettimeofday() + 1, "ImmichKiosk_StatsRefresh", $hash);
  }
  elsif ($attr =~ /^(albumRefreshInterval|progressInterval)$/ && $init_done) {
    # attribute value is applied after this function returns
    RemoveInternalTimer($hash, "ImmichKiosk_StartTimers");
    InternalTimer(gettimeofday() + 1, "ImmichKiosk_StartTimers", $hash);
  }
  elsif ($attr eq "disable" && $init_done) {
    if ($cmd eq "set" && $val) {
      RemoveInternalTimer($hash);
      readingsSingleUpdate($hash, "state", "disabled", 1);
    }
    else {
      # re-enabled: restart timers, rotation and reread after the attribute is removed
      RemoveInternalTimer($hash, "ImmichKiosk_Startup");
      InternalTimer(gettimeofday() + 1, "ImmichKiosk_Startup", $hash);
    }
  }
  return;
}
##############################################################################
# Immich: album list
##############################################################################
sub ImmichKiosk_Reread {
  my ($hash, $next) = @_;
  my $name = $hash->{NAME};
  return if (IsDisabled($name));
  my $key = ImmichKiosk_GetSecret($hash, "apiKey");
  return ImmichKiosk_Error($hash, "Immich", "apiKey not set - set $name apiKey <key>") if (!$key);
  ImmichKiosk_Http($hash, {
    url      => "$hash->{IMMICH_URL}/api/albums",
    timeout  => 10,
    method   => "GET",
    header   => "Accept: application/json\r\nx-api-key: $key",
    hash     => $hash,
    next     => $next,
    callback => \&ImmichKiosk_RereadCallback,
  });
  return;
}
sub ImmichKiosk_RereadCallback {
  my ($param, $err, $data) = @_;
  my $hash = $param->{hash};
  my $name = $hash->{NAME};
  my $code = $param->{code} // 0;
  if ($err || $code != 200) {
    ImmichKiosk_Error($hash, "Immich", "album reread failed: " . ImmichKiosk_HttpMsg($param, $err, $data, "album.read"));
    return;
  }
  my $list = eval { JSON::PP::decode_json($data) };
  if (ref($list) ne "ARRAY") {
    ImmichKiosk_Error($hash, "Immich", "album reread failed: invalid response from $hash->{IMMICH_URL}");
    return;
  }
  ImmichKiosk_ClearError($hash, "Immich");
  $IK_RAW{$name} = $list;
  ImmichKiosk_PeopleFetch($hash, $param->{next}, 1, []);
  return;
}
sub ImmichKiosk_PeopleFetch {
  my ($hash, $next, $page, $acc) = @_;
  my $key = ImmichKiosk_GetSecret($hash, "apiKey") // "";
  ImmichKiosk_Http($hash, {
    url      => "$hash->{IMMICH_URL}/api/people?withHidden=true&size=1000&page=$page",
    timeout  => 10,
    method   => "GET",
    header   => "Accept: application/json\r\nx-api-key: $key",
    hash     => $hash,
    next     => $next,
    ikPage   => $page,
    ikAcc    => $acc,
    callback => \&ImmichKiosk_PeopleCallback,
  });
  return;
}
sub ImmichKiosk_PeopleCallback {
  my ($param, $err, $data) = @_;
  my $hash = $param->{hash};
  my $name = $hash->{NAME};
  my $res  = (!$err && ($param->{code} // 0) == 200) ? eval { JSON::PP::decode_json($data) } : undef;
  if (ref($res) ne "HASH" || ref($res->{people}) ne "ARRAY") {
    my $msg = "people not available: " . ($res ? "invalid response" : ImmichKiosk_HttpMsg($param, $err, $data, "person.read"));
    # only an error if people are used; otherwise a hint (permission person.read is optional)
    if (AttrVal($name, "virtualAlbums", "") =~ /@/ || AttrVal($name, "excludePeople", "") ne "") {
      ImmichKiosk_Error($hash, "Immich", $msg);
    }
    else {
      Log3($name, 4, ImmichKiosk_LogPrefix($name) . "$msg");
    }
    return ImmichKiosk_RereadDone($hash, $param->{next});
  }
  # hidden persons are kept (only usable in excludePeople)
  push(@{$param->{ikAcc}}, grep { ($_->{name} // "") ne "" } @{$res->{people}});
  return ImmichKiosk_PeopleFetch($hash, $param->{next}, $param->{ikPage} + 1, $param->{ikAcc}) if ($res->{hasNextPage});
  $IK_PEOPLE{$name} = $param->{ikAcc};
  return ImmichKiosk_RereadDone($hash, $param->{next});
}
sub ImmichKiosk_RereadDone {
  my ($hash, $next) = @_;
  my $name = $hash->{NAME};
  ImmichKiosk_BuildAlbums($hash, {});
  readingsBeginUpdate($hash);
  readingsBulkUpdate($hash, "lastReread", TimeNow());
  readingsBulkUpdate($hash, "state", ReadingsVal($name, "album", "ready"));
  readingsEndUpdate($hash, 1);
  if (ref($next) eq "CODE") {
    $next->();
  }
  else {
    # image count of the current album may have changed
    ImmichKiosk_StatsRefresh($hash);
  }
  return;
}
sub ImmichKiosk_BuildAlbums {
  my ($hash, $ov) = @_;
  my $name = $hash->{NAME};
  my $av   = sub { exists($ov->{$_[0]}) ? $ov->{$_[0]} : AttrVal($name, $_[0], $_[1]) };
  my %excl = map { $_ => 1 } split(/[\s,]+/, $av->("albumExclude", ""));
  my (%albums, @empty, @excluded);
  for my $al (@{$IK_RAW{$name} // []}) {
    # skip empty albums
    if (!$al->{assetCount} || !$al->{id}) {
      push(@empty, $al->{albumName} // "?");
      next;
    }
    my $n = ImmichKiosk_CleanName($al->{albumName});
    if ($n eq "" || $excl{$n}) {
      push(@excluded, $n eq "" ? ($al->{albumName} // "?") : $n);
      next;
    }
    my ($base, $i) = ($n, 2);
    while (exists($albums{$n})) {
      $n = "$base-$i";
      $i++;
    }
    $albums{$n} = { ids => [ $al->{id} ], count => $al->{assetCount}, label => encode("UTF-8", $al->{albumName} // "") };
  }
  my @real = sort keys %albums;
  # people: cleaned name (like album names) -> id, label
  # hidden persons: only for excludePeople, not in peopleList / virtualAlbums;
  # visible persons first, so they keep the plain name on name collisions
  my (%people, %allPeople);
  for my $pe (sort { ($a->{isHidden} ? 1 : 0) <=> ($b->{isHidden} ? 1 : 0) } @{$IK_PEOPLE{$name} // []}) {
    my $n = ImmichKiosk_CleanName($pe->{name});
    next if ($n eq "");
    my ($base, $i) = ($n, 2);
    while (exists($allPeople{$n})) {
      $n = "$base-$i";
      $i++;
    }
    $allPeople{$n} = { id => $pe->{id}, label => encode("UTF-8", $pe->{name}), hidden => $pe->{isHidden} ? 1 : 0 };
    $people{$n} = $allPeople{$n} if (!$pe->{isHidden});
  }
  $hash->{helper}{people} = \%allPeople if ($IK_PEOPLE{$name});
  my %pid = map { lc($_) => $people{$_}{id} } keys %people;
  for my $def (split(/\s+/, $av->("virtualAlbums", ""))) {
    my ($vname, $members) = split(/=/, $def, 2);
    next if (!defined($members) || $vname eq "");
    # people: @a,@b = any of them, @a+@b = all together
    if ($members =~ /^@/) {
      my $all = $members =~ /\+/ ? 1 : 0;
      my (@pids, @pmiss);
      for my $pn (map { s/^@//r } split(/[,+]/, $members)) {
        my $id = $pid{lc($pn)} // ($pn =~ /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i ? $pn : undef);
        if (defined($id)) {
          push(@pids, $id);
        }
        else {
          push(@pmiss, $pn);
        }
      }
      Log3($name, 3, ImmichKiosk_LogPrefix($name) . "virtual album $vname - people not found: @pmiss") if (@pmiss && $IK_PEOPLE{$name});
      Log3($name, 4, ImmichKiosk_LogPrefix($name) . "virtual album $vname: " . scalar(@pids) . " person(s), " . ($all ? "all together" : "any of them"));
      # people missing: incomplete selection would show the wrong images
      $albums{$vname} = { ids => [ map { "person:$_" } @pids ], peopleAll => $all, count => undef, label => $vname, virtual => 1 }
        if (@pids && !@pmiss);
      next;
    }
    # star rating: rating:1 .. rating:5 (kiosk URL parameter rating, exact number of stars)
    if ($members =~ /^rating:/) {
      if ($members =~ /^rating:([1-5])$/) {
        $albums{$vname} = { ids => [ "rating:$1" ], count => undef, label => $vname, virtual => 1 };
      }
      else {
        Log3($name, 3, ImmichKiosk_LogPrefix($name) . "virtual album $vname - invalid rating '$members' (allowed: rating:1 .. rating:5)");
      }
      next;
    }
    my (@ids, @miss, %seen);
    my $count = 0;
    my @m = split(/,/, $members);
    # special kiosk keyword (all, owned, shared, favorites)
    if (@m == 1 && $IK_SPECIAL{$m[0]}) {
      $albums{$vname} = { ids => [ $m[0] ], count => undef, label => $vname, virtual => 1 };
      next;
    }
    for my $p (@m) {
      my @hit;
      if ($p =~ /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i) {
        @hit = grep { $albums{$_}{ids}[0] eq $p } @real;
        push(@ids, $p) if (!@hit && !$seen{$p}++);
      }
      else {
        # prefix match, e.g. Istanbul -> Istanbul-2026
        @hit = grep { /^\Q$p\E/ } @real;
        push(@miss, $p) if (!@hit);
      }
      for my $h (@hit) {
        my $id = $albums{$h}{ids}[0];
        next if ($seen{$id}++);
        push(@ids, $id);
        $count += $albums{$h}{count};
      }
    }
    Log3($name, 3, ImmichKiosk_LogPrefix($name) . "virtual album $vname - not found: @miss") if (@miss);
    Log3($name, 4, ImmichKiosk_LogPrefix($name) . "virtual album $vname: " . scalar(@ids) . " album(s), $count images");
    $albums{$vname} = { ids => \@ids, count => $count, label => $vname, virtual => 1 } if (@ids);
  }
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "albums: " . scalar(@{$IK_RAW{$name} // []}) . " from Immich, " . scalar(keys %albums) . " selectable"
               . (@empty ? ", empty: " . join(",", @empty) : "") . (@excluded ? ", excluded/unnamed: " . join(",", @excluded) : ""));
  # own labels, e.g. for virtual albums: Favoriten=🩵 Favoriten,Porsche-Museum=🏎️ Porsche Museum
  for my $def (split(/\s*[,\n]\s*/, $av->("albumLabels", ""))) {
    my ($an, $lbl) = split(/\s*=\s*/, $def, 2);
    next if (!defined($lbl) || $lbl eq "");
    if ($albums{$an}) {
      $albums{$an}{label} = $lbl;
    }
    else {
      Log3($name, 3, ImmichKiosk_LogPrefix($name) . "albumLabels: unknown album '$an'");
    }
  }
  # pinned albums first (attribute order), rest alphabetical
  my @pinned = grep { exists($albums{$_}) } split(/[\s,]+/, $av->("albumOrder", ""));
  my %pin    = map { $_ => 1 } @pinned;
  my @order  = (@pinned, sort { lc($a) cmp lc($b) } grep { !$pin{$_} } keys %albums);
  $hash->{helper}{albums} = \%albums;
  $hash->{helper}{order}  = \@order;
  readingsBeginUpdate($hash);
  readingsBulkUpdateIfChanged($hash, "albumList", join(",", @order));
  readingsBulkUpdateIfChanged($hash, "albumLabelList", join(",", map { ImmichKiosk_Label($albums{$_}, $_) } @order));
  # label of the current album may have changed in Immich
  my $cur = ReadingsVal($name, "album", "");
  readingsBulkUpdateIfChanged($hash, "albumLabel", ImmichKiosk_Label($albums{$cur}, $cur)) if ($albums{$cur});
  readingsBulkUpdateIfChanged($hash, "albumCount", scalar(@order));
  readingsBulkUpdateIfChanged($hash, "peopleList", join(",", sort { lc($a) cmp lc($b) } keys %people)) if ($IK_PEOPLE{$name});
  # persistent via statefile, so albums are selectable after restart before the first reread
  readingsBulkUpdateIfChanged($hash, ".albumData", JSON::PP->new->canonical->encode(\%albums));
  readingsEndUpdate($hash, 1);
  return;
}
sub ImmichKiosk_LoadAlbums {
  my ($hash) = @_;
  return if ($hash->{helper}{albums});
  my $name = $hash->{NAME};
  my $a = eval { JSON::PP->new->decode(ReadingsVal($name, ".albumData", "")) };
  return if (ref($a) ne "HASH");
  $hash->{helper}{albums} = $a;
  $hash->{helper}{order}  = [ grep { exists($a->{$_}) } split(/,/, ReadingsVal($name, "albumList", "")) ];
  return;
}
##############################################################################
# Album selection / URL
##############################################################################
sub ImmichKiosk_SelectAlbum {
  # $stats: [images, slides] already calculated by the rotation
  my ($hash, $album, $fromRotation, $stats) = @_;
  my $name = $hash->{NAME};
  ImmichKiosk_LoadAlbums($hash);
  my $e = $hash->{helper}{albums}{$album};
  return "unknown album '$album'" if (!$e);
  # manual album change stops rotation
  if (!$fromRotation && ReadingsVal($name, "rotation", "off") eq "on") {
    Log3($name, 3, ImmichKiosk_LogPrefix($name) . "manual album change - stopping rotation");
    ImmichKiosk_Rotate($hash, "stop");
  }
  readingsBeginUpdate($hash);
  readingsBulkUpdate($hash, "album", $album);
  readingsBulkUpdate($hash, "albumId", join(",", @{$e->{ids}}));
  readingsBulkUpdate($hash, "albumLabel", ImmichKiosk_Label($e, $album));
  readingsBulkUpdate($hash, "url", ImmichKiosk_BuildUrl($hash, $e, 0));
  readingsBulkUpdate($hash, "state", ImmichKiosk_IsOffline($name) ? "offline" : $album);
  readingsEndUpdate($hash, 1);
  Log3($name, 3, ImmichKiosk_LogPrefix($name) . "loading album $album");
  if ($stats) {
    ImmichKiosk_StatsUpdate($hash, $album, @{$stats});
  }
  else {
    ImmichKiosk_Stats($hash, $album, sub { ImmichKiosk_StatsUpdate($hash, $album, @_) });
  }
  return ImmichKiosk_SendUrl($hash, $e);
}
sub ImmichKiosk_BuildUrl {
  my ($hash, $e, $withSecret) = @_;
  my $name = $hash->{NAME};
  my $offline = ImmichKiosk_IsOffline($name);
  # offline mode: album of attribute offlineAlbum (only used by kiosk for downloading the offline assets)
  $e = ImmichKiosk_OfflineEntry($hash) if ($offline);
  # person:<id> -> person=<id>, rating:<n> -> rating=<n>, otherwise album=<id or keyword>
  my @p = map { /^person:(.+)$/ ? "person=" . ImmichKiosk_UrlEnc($1) : /^rating:([1-5])$/ ? "rating=$1" : "album=" . ImmichKiosk_UrlEnc($_) } @{$e->{ids}};
  push(@p, "require_all_people=true") if ($e->{peopleAll});
  push(@p, "use_offline_mode=true") if ($offline);
  push(@p, map { "exclude_person=" . ImmichKiosk_UrlEnc($_) } ImmichKiosk_ExcludeIds($hash));
  my $dur = AttrVal($name, "imageDuration", "");
  push(@p, "duration=$dur") if ($dur ne "");
  my $layout = AttrVal($name, "layout", "");
  push(@p, "layout=$layout") if ($layout ne "");
  my $svs = AttrVal($name, "splitviewSource", "");
  push(@p, "splitview_source=$svs") if ($svs ne "");
  my $spb = AttrVal($name, "showProgressBar", "");
  push(@p, "show_progress_bar=" . ($spb ? "true" : "false")) if ($spb ne "");
  my $pbp = AttrVal($name, "progressBarPosition", "");
  push(@p, "progress_bar_position=$pbp") if ($pbp ne "");
  my $tr = AttrVal($name, "transition", "");
  push(@p, "transition=$tr") if ($tr ne "");
  my $extra = AttrVal($name, "urlParams", "");
  $extra =~ s/^[?&]+//;
  push(@p, $extra) if ($extra ne "");
  if ($withSecret) {
    my $pw = ImmichKiosk_GetSecret($hash, "kioskPassword");
    push(@p, "password=" . ImmichKiosk_UrlEnc($pw)) if (defined($pw) && $pw ne "");
  }
  my $base = $hash->{KIOSK_URL};
  return $base . ($base =~ /\?/ ? "&" : "?") . join("&", @p);
}
sub ImmichKiosk_ExcludeIds {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  my %pid  = map { lc($_) => $hash->{helper}{people}{$_}{id} } keys %{$hash->{helper}{people} // {}};
  my @ids;
  for my $x (split(/[\s,]+/, AttrVal($name, "excludePeople", ""))) {
    # @ is optional, same notation as in virtualAlbums
    $x =~ s/^@//;
    next if ($x eq "");
    my $id = $pid{lc($x)} // ($x =~ /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i ? $x : undef);
    if (defined($id)) {
      push(@ids, $id);
    }
    else {
      Log3($name, 3, ImmichKiosk_LogPrefix($name) . "excludePeople: unknown person '$x'");
    }
  }
  return @ids;
}
sub ImmichKiosk_ReloadCurrent {
  my ($hash) = @_;
  # offline mode: only the offline URL is relevant
  return ImmichKiosk_OfflineSend($hash) if (ImmichKiosk_IsOffline($hash->{NAME}));
  my $album = ReadingsVal($hash->{NAME}, "album", "");
  ImmichKiosk_SelectAlbum($hash, $album, 1) if ($album ne "" && $hash->{helper}{albums}{$album});
  return;
}
sub ImmichKiosk_SendUrl {
  my ($hash, $e) = @_;
  return if (AttrVal($hash->{NAME}, "fullyUrl", "") eq "");
  my $url = ImmichKiosk_BuildUrl($hash, $e, 1);
  # store as start URL (survives tablet restarts), then load it
  return ImmichKiosk_Fully($hash, "setStringSetting", { key => "startURL", value => $url },
    sub { ImmichKiosk_Fully($hash, "loadStartURL", {}) });
}
##############################################################################
# Offline mode (immich-kiosk offline_mode, URL parameter use_offline_mode)
##############################################################################
sub ImmichKiosk_IsOffline {
  my ($name) = @_;
  return ReadingsVal($name, "offlineMode", "off") eq "on" ? 1 : 0;
}
sub ImmichKiosk_OfflineEntry {
  # album entry for the offline URL; without attribute offlineAlbum: no album parameter (kiosk config applies)
  # list context: (entry, album name or undef)
  my ($hash, $errRef) = @_;
  my $none = { ids => [] };
  my $oa = AttrVal($hash->{NAME}, "offlineAlbum", "");
  return wantarray ? ($none, undef) : $none if ($oa eq "");
  ImmichKiosk_LoadAlbums($hash);
  my ($album, $err) = ImmichKiosk_ResolveAlbum($hash, $oa);
  if ($err || !$hash->{helper}{albums}{$album}) {
    $$errRef = "offlineAlbum: " . ($err // "unknown album '$oa'") if ($errRef);
    return wantarray ? ($none, undef) : $none;
  }
  my $e = $hash->{helper}{albums}{$album};
  return wantarray ? ($e, $album) : $e;
}
sub ImmichKiosk_Offline {
  my ($hash, $mode) = @_;
  my $name = $hash->{NAME};
  # already in the requested mode: nothing to do (no tablet reload, safe for automations)
  return if (ImmichKiosk_IsOffline($name) == ($mode eq "on" ? 1 : 0));
  if ($mode eq "on") {
    # check offlineAlbum before changing anything
    my $err;
    ImmichKiosk_OfflineEntry($hash, \$err);
    return $err if ($err);
    # rotation would replace the offline URL: stop it and remember it for offline off
    if (ReadingsVal($name, "rotation", "off") eq "on") {
      ImmichKiosk_Rotate($hash, "stop");
      readingsSingleUpdate($hash, ".offlineRotation", 1, 0);
    }
    # album to return to with offline off
    readingsSingleUpdate($hash, ".offlineReturn", ReadingsVal($name, "album", ""), 0);
    readingsSingleUpdate($hash, "offlineMode", "on", 1);
    Log3($name, 3, ImmichKiosk_LogPrefix($name) . "offline mode on");
    return ImmichKiosk_OfflineSend($hash);
  }
  my $resume     = ReadingsNum($name, ".offlineRotation", 0);
  readingsDelete($hash, ".offlineRotation");
  readingsSingleUpdate($hash, "offlineMode", "off", 1);
  Log3($name, 3, ImmichKiosk_LogPrefix($name) . "offline mode off" . ($resume ? ", resuming rotation" : ""));
  my $album = ReadingsVal($name, ".offlineReturn", "");
  readingsDelete($hash, ".offlineReturn");
  my $known = $album ne "" && $hash->{helper}{albums}{$album};
  # back to the album before offline mode (online URL); a remembered rotation continues with it
  my $ret = $known ? ImmichKiosk_SelectAlbum($hash, $album, 1) : undef;
  if (!$known) {
    # no album before offline mode (or no longer existing): clear the offline album readings
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, $_, "-") for (qw(album albumId albumLabel albumImages albumSlides albumDuration));
    readingsBulkUpdate($hash, "state", "ready");
    readingsEndUpdate($hash, 1);
  }
  ImmichKiosk_Rotate($hash, "start") if ($resume);
  return $ret;
}
sub ImmichKiosk_OfflineSend {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  my $err;
  my ($e, $album) = ImmichKiosk_OfflineEntry($hash, \$err);
  Log3($name, 3, ImmichKiosk_LogPrefix($name) . "$err - offline URL without album") if ($err);
  # album readings: offline album, without attribute offlineAlbum just "offline"
  readingsBeginUpdate($hash);
  readingsBulkUpdate($hash, "album", $album // "offline");
  readingsBulkUpdate($hash, "albumId", defined($album) ? join(",", @{$e->{ids}}) : "-");
  readingsBulkUpdate($hash, "albumLabel", defined($album) ? ImmichKiosk_Label($e, $album) : "offline");
  if (!defined($album)) {
    readingsBulkUpdate($hash, $_, "-") for (qw(albumImages albumSlides albumDuration));
  }
  readingsBulkUpdate($hash, "url", ImmichKiosk_BuildUrl($hash, undef, 0));
  readingsBulkUpdate($hash, "state", "offline");
  readingsEndUpdate($hash, 1);
  ImmichKiosk_Stats($hash, $album, sub { ImmichKiosk_StatsUpdate($hash, $album, @_) }) if (defined($album));
  return ImmichKiosk_SendUrl($hash, undef);
}
##############################################################################
# Rotation: start | stop | next | prev | resume
##############################################################################
sub ImmichKiosk_Rotate {
  my ($hash, $cmd) = @_;
  my $name = $hash->{NAME};
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "rotation $cmd");
  if ($cmd eq "stop") {
    RemoveInternalTimer($hash, "ImmichKiosk_RotateTimer");
    # invalidate pending asynchronous rotation steps
    $hash->{helper}{rotGen}++;
    readingsBeginUpdate($hash);
    readingsBulkUpdate($hash, "rotation", "off");
    readingsBulkUpdate($hash, "rotationUntil", "-");
    readingsBulkUpdate($hash, "rotationDuration", "-");
    readingsBulkUpdate($hash, "rotationProgress", 0);
    readingsBulkUpdate($hash, ".rotationUntilTs", 0);
    readingsBulkUpdate($hash, ".rotationStartTs", 0);
    readingsEndUpdate($hash, 1);
    Log3($name, 3, ImmichKiosk_LogPrefix($name) . "rotation stopped");
    return;
  }
  readingsSingleUpdate($hash, "rotation", "on", 1) if ($cmd eq "start");
  return if (ReadingsVal($name, "rotation", "off") ne "on");
  # after restart: show the running album until its end
  if ($cmd eq "resume") {
    my $ts = ReadingsNum($name, ".rotationUntilTs", 0);
    if ($ts > time() + 5) {
      ImmichKiosk_RotateAt($hash, $ts);
      Log3($name, 3, ImmichKiosk_LogPrefix($name) . "rotation resumed until " . FmtDateTime($ts));
      return;
    }
  }
  # direction: start = 0 (keep current album), prev = -1, otherwise +1
  my $dir = $cmd eq "start" ? 0 : $cmd eq "prev" ? -1 : 1;
  my $gen = ++$hash->{helper}{rotGen};
  # fallback timer if Immich does not answer - replaced on success
  ImmichKiosk_RotateAt($hash, time() + AttrVal($name, "rotationRetry", 300));
  ImmichKiosk_Reread($hash, sub { ImmichKiosk_RotateNext($hash, $dir, $gen) });
  return;
}
sub ImmichKiosk_RotateAt {
  my ($hash, $ts) = @_;
  Log3($hash->{NAME}, 4, ImmichKiosk_LogPrefix($hash->{NAME}) . "rotation timer set to " . FmtDateTime($ts));
  RemoveInternalTimer($hash, "ImmichKiosk_RotateTimer");
  InternalTimer($ts, "ImmichKiosk_RotateTimer", $hash);
  return;
}
sub ImmichKiosk_RotateTimer {
  my ($hash) = @_;
  return if (IsDisabled($hash->{NAME}));
  ImmichKiosk_Rotate($hash, "next");
  return;
}
sub ImmichKiosk_RotationList {
  my ($hash) = @_;
  my %ex = map { $_ => 1 } split(/[\s,]+/, AttrVal($hash->{NAME}, "rotationExclude", ""));
  my $a  = $hash->{helper}{albums} // {};
  # real albums in list order, without virtual albums and exclusions
  return grep { !$a->{$_}{virtual} && !$ex{$_} } @{$hash->{helper}{order} // []};
}
sub ImmichKiosk_RotateNext {
  my ($hash, $dir, $gen) = @_;
  my $name = $hash->{NAME};
  return if ($gen != $hash->{helper}{rotGen} || ReadingsVal($name, "rotation", "off") ne "on");
  my @real = ImmichKiosk_RotationList($hash);
  if (!@real) {
    # retry timer of ImmichKiosk_Rotate stays active
    ImmichKiosk_Error($hash, "Immich", "rotation: no albums available (all excluded, virtual or empty)");
    return;
  }
  my $cur  = ReadingsVal($name, "album", "");
  my $keep = (!$dir && grep { $_ eq $cur } @real) ? 1 : 0;
  my $n;
  if ($keep) {
    $n = $cur;
  }
  else {
    $dir ||= 1;
    # position of the last rotation album; unknown -> next: first, prev: last
    my $last  = ReadingsVal($name, ".rotationLast", "");
    my ($pos) = grep { $real[$_] eq $last } 0 .. $#real;
    $pos = $dir > 0 ? -1 : 0 if (!defined($pos));
    $n = $real[($pos + $dir) % @real];
  }
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "rotation list (" . scalar(@real) . "): " . join(",", @real) . "; current $cur, last "
               . ReadingsVal($name, ".rotationLast", "-") . ", direction $dir -> $n" . ($keep ? " (kept)" : ""));
  ImmichKiosk_Stats($hash, $n, sub { ImmichKiosk_RotateApply($hash, { album => $n, keep => $keep, gen => $gen }, @_) });
  return;
}
##############################################################################
# Album statistics: images, slides (per layout), duration
##############################################################################
sub ImmichKiosk_Stats {
  # calls $cb->(images, slides); undef = unknown
  my ($hash, $album, $cb) = @_;
  my $name   = $hash->{NAME};
  my $e      = $hash->{helper}{albums}{$album} // return $cb->(undef, undef);
  my $layout = AttrVal($name, "layout", "single");
  my @ids    = @{$e->{ids}};
  my $fav    = (@ids == 1 && $ids[0] eq "favorites") ? 1 : 0;
  my $person = (@ids && $ids[0] =~ /^person:/) ? 1 : 0;
  my $rating = (@ids == 1 && $ids[0] =~ /^rating:([1-5])$/) ? $1 : 0;
  return $cb->(undef, undef) if (!@ids);
  # other kiosk keywords (all, owned, shared): would require counting the whole library
  return $cb->(undef, undef) if (!$fav && $IK_SPECIAL{$ids[0]});
  # single: every asset is one slide, no EXIF query needed
  return $cb->($e->{count}, $e->{count}) if (!$fav && !$person && !$rating && $layout eq "single");
  my $ctx = { album => $album, layout => $layout, cb => $cb, count => $e->{count}, fav => $fav,
              person => $person, rating => $rating, all => $e->{peopleAll}, npeople => scalar(@ids),
              ids => ($fav || $rating) ? [undef] : [@ids], land => 0, port => 0, square => 0, page => 1 };
  ImmichKiosk_StatsFetch($hash, $ctx);
  return;
}
sub ImmichKiosk_StatsFetch {
  my ($hash, $ctx) = @_;
  my $key = ImmichKiosk_GetSecret($hash, "apiKey") // "";
  my %q   = (type => "IMAGE", withExif => JSON::PP::true(), size => 1000, page => 0 + $ctx->{page});
  if ($ctx->{fav}) {
    $q{isFavorite} = JSON::PP::true();
  }
  elsif ($ctx->{rating}) {
    $q{rating} = 0 + $ctx->{rating};
  }
  elsif ($ctx->{person}) {
    # one person per query, any/all is resolved by asset id in ImmichKiosk_StatsParse
    $q{personIds} = [ $ctx->{ids}[0] =~ s/^person://r ];
  }
  else {
    # one album per query: several albumIds would only match assets contained in all of them
    $q{albumIds} = [ $ctx->{ids}[0] ];
  }
  ImmichKiosk_Http($hash, {
    url      => "$hash->{IMMICH_URL}/api/search/metadata",
    method   => "POST",
    data     => JSON::PP->new->encode(\%q),
    timeout  => 15,
    header   => "x-api-key: $key\r\nContent-Type: application/json\r\nAccept: application/json",
    hash     => $hash,
    ctx      => $ctx,
    callback => \&ImmichKiosk_StatsParse,
  });
  return;
}
sub ImmichKiosk_StatsParse {
  my ($param, $err, $data) = @_;
  my $hash  = $param->{hash};
  my $ctx   = $param->{ctx};
  my $res   = (!$err && ($param->{code} // 0) == 200) ? eval { JSON::PP::decode_json($data) } : undef;
  my $items = (ref($res) eq "HASH" && ref($res->{assets}) eq "HASH") ? $res->{assets}{items} : undef;
  if (ref($items) ne "ARRAY") {
    my $msg = ($err || ($param->{code} // 0) != 200) ? ImmichKiosk_HttpMsg($param, $err, $data, "asset.read") : "invalid response";
    ImmichKiosk_Error($hash, "Immich", "image formats for $ctx->{album} not available ($msg), using asset count");
    return $ctx->{cb}->($ctx->{count}, $ctx->{count});
  }
  for my $as (@{$items}) {
    my $e = ref($as->{exifInfo}) eq "HASH" ? $as->{exifInfo} : {};
    my ($w, $h) = ($e->{exifImageWidth} // 0, $e->{exifImageHeight} // 0);
    # EXIF orientation 5-8 = rotated by 90 degrees -> swap width/height
    ($w, $h) = ($h, $w) if (($e->{orientation} // "") =~ /^[5-8]$/);
    # square or without EXIF dimensions: always shown as single slide
    my $cls = $h > $w ? "port" : $w > $h ? "land" : "square";
    if ($ctx->{person}) {
      # people: collect per asset, an image may show several of the persons
      $ctx->{cls}{$as->{id} // ""} = $cls;
      $ctx->{hit}{$as->{id} // ""}++;
    }
    else {
      $ctx->{$cls}++;
    }
  }
  my $next = $res->{assets}{nextPage};
  if (defined($next) && $next ne "") {
    $ctx->{page} = $next;
    return ImmichKiosk_StatsFetch($hash, $ctx);
  }
  # next album of a virtual album
  shift(@{$ctx->{ids}});
  if (@{$ctx->{ids}}) {
    $ctx->{page} = 1;
    return ImmichKiosk_StatsFetch($hash, $ctx);
  }
  if ($ctx->{person}) {
    # any of them: union; all together: images that contain every person
    for my $id (keys %{$ctx->{cls} // {}}) {
      next if ($ctx->{all} && $ctx->{hit}{$id} < $ctx->{npeople});
      $ctx->{$ctx->{cls}{$id}}++;
    }
  }
  my ($l, $p, $q) = @{$ctx}{qw(land port square)};
  my %slides = (
    portrait              => $p,
    landscape             => $l,
    # two portrait images share one slide
    splitview             => $l + $q + int(($p + 1) / 2),
    # two landscape images share one slide
    "splitview-landscape" => $p + $q + int(($l + 1) / 2),
  );
  my $slides = $slides{$ctx->{layout}} // ($l + $p + $q);
  Log3($hash->{NAME}, 4, ImmichKiosk_LogPrefix($hash->{NAME}) . "$ctx->{album}: landscape $l, portrait $p, square/unknown $q, layout $ctx->{layout} -> $slides slides");
  # favorites / people / rating: counted images; albums: asset count from Immich
  return $ctx->{cb}->(($ctx->{fav} || $ctx->{person} || $ctx->{rating}) ? $l + $p + $q : $ctx->{count}, $slides);
}
sub ImmichKiosk_Secs {
  my ($hash, $slides) = @_;
  my $name = $hash->{NAME};
  return $slides * (AttrVal($name, "imageDuration", 60) + AttrVal($name, "imageBuffer", 0));
}
sub ImmichKiosk_FmtDur {
  my ($secs) = @_;
  # HH:MM, hours may exceed 24
  return sprintf("%02d:%02d", int($secs / 3600), int($secs % 3600 / 60));
}
sub ImmichKiosk_StatsUpdate {
  my ($hash, $album, $images, $slides) = @_;
  my $name = $hash->{NAME};
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "$album: images " . ($images // "-") . ", slides " . ($slides // "-"));
  # album changed in the meantime
  return if (ReadingsVal($name, "album", "") ne $album);
  readingsBeginUpdate($hash);
  readingsBulkUpdate($hash, "albumImages", $images // "-");
  readingsBulkUpdate($hash, "albumSlides", $slides // "-");
  readingsBulkUpdate($hash, "albumDuration", defined($slides) ? ImmichKiosk_FmtDur(ImmichKiosk_Secs($hash, $slides)) : "-");
  readingsEndUpdate($hash, 1);
  return;
}
sub ImmichKiosk_CurrentChanged {
  my ($hash) = @_;
  my $name  = $hash->{NAME};
  # offline mode: album readings follow attribute offlineAlbum
  return ImmichKiosk_OfflineSend($hash) if (ImmichKiosk_IsOffline($name));
  my $album = ReadingsVal($name, "album", "");
  my $e     = $hash->{helper}{albums}{$album};
  if ($album ne "" && !$e) {
    Log3($name, 3, ImmichKiosk_LogPrefix($name) . "current album $album no longer exists");
    return;
  }
  return if (!$e);
  # members changed: update albumId, url and display (no rotation stop, rotation never shows virtual albums)
  if (join(",", @{$e->{ids}}) ne ReadingsVal($name, "albumId", "")) {
    Log3($name, 3, ImmichKiosk_LogPrefix($name) . "members of current album $album changed, reloading");
    ImmichKiosk_SelectAlbum($hash, $album, 1);
    return;
  }
  ImmichKiosk_StatsRefresh($hash);
  return;
}
sub ImmichKiosk_StatsRefresh {
  my ($hash) = @_;
  my $album = ReadingsVal($hash->{NAME}, "album", "");
  return if ($album eq "" || !$hash->{helper}{albums}{$album});
  ImmichKiosk_Stats($hash, $album, sub { ImmichKiosk_StatsUpdate($hash, $album, @_) });
  return;
}
sub ImmichKiosk_RotateApply {
  my ($hash, $ctx, $images, $slides) = @_;
  my $name = $hash->{NAME};
  my $n    = $ctx->{album};
  # stopped or superseded in the meantime
  return if ($ctx->{gen} != $hash->{helper}{rotGen} || ReadingsVal($name, "rotation", "off") ne "on");
  my $s    = (!$slides || $slides < 1) ? 1 : $slides;
  my $secs = ImmichKiosk_Secs($hash, $s);
  my $max  = AttrVal($name, "rotationMax", 0);
  $secs = $max if ($max && $secs > $max);
  my $ts  = int(time() + $secs);
  my $dur = ImmichKiosk_FmtDur($secs);
  readingsBeginUpdate($hash);
  readingsBulkUpdate($hash, ".rotationLast", $n);
  readingsBulkUpdate($hash, ".rotationStartTs", int(time()));
  readingsBulkUpdate($hash, ".rotationUntilTs", $ts);
  readingsBulkUpdate($hash, "rotationAlbum", $n);
  readingsBulkUpdate($hash, "rotationUntil", substr(FmtTime($ts), 0, 5));
  readingsBulkUpdate($hash, "rotationDuration", $dur);
  readingsBulkUpdate($hash, "rotationProgress", 0);
  readingsEndUpdate($hash, 1);
  ImmichKiosk_RotateAt($hash, $ts);
  if ($ctx->{keep}) {
    ImmichKiosk_StatsUpdate($hash, $n, $images, $slides);
  }
  else {
    ImmichKiosk_SelectAlbum($hash, $n, 1, [ $images, $slides ]);
  }
  Log3($name, 3, ImmichKiosk_LogPrefix($name) . "rotation - $n ($s slides, $dur) until " . FmtDateTime($ts) . ($ctx->{keep} ? " (current album)" : ""));
  return;
}
sub ImmichKiosk_ProgressTimer {
  my ($hash) = @_;
  my $name = $hash->{NAME};
  my $pi   = AttrVal($name, "progressInterval", 300);
  InternalTimer(gettimeofday() + $pi, "ImmichKiosk_ProgressTimer", $hash) if ($pi > 0);
  my $p = 0;
  if (ReadingsVal($name, "rotation", "off") eq "on") {
    my $s = ReadingsNum($name, ".rotationStartTs", 0);
    my $e = ReadingsNum($name, ".rotationUntilTs", 0);
    if ($s > 0 && $e > $s) {
      $p = int((time() - $s) * 100 / ($e - $s));
      $p = 0   if ($p < 0);
      $p = 100 if ($p > 100);
    }
  }
  Log3($name, 5, ImmichKiosk_LogPrefix($name) . "rotation progress $p%");
  readingsSingleUpdate($hash, "rotationProgress", $p, 1) if (ReadingsVal($name, "rotationProgress", "") ne $p);
  return;
}
##############################################################################
# Fully Kiosk Browser REST API
##############################################################################
sub ImmichKiosk_Fully {
  my ($hash, $cmd, $args, $next) = @_;
  my $name = $hash->{NAME};
  my $base = AttrVal($name, "fullyUrl", "");
  return "attribute fullyUrl not set" if ($base eq "");
  $base =~ s{/+$}{};
  my $pw = ImmichKiosk_GetSecret($hash, "fullyPassword") // "";
  return ImmichKiosk_Error($hash, "Fully", "fullyPassword not set - set $name fullyPassword <pw>") if ($pw eq "");
  my $q  = "cmd=$cmd&type=json&password=" . ImmichKiosk_UrlEnc($pw);
  $q .= "&$_=" . ImmichKiosk_UrlEnc($args->{$_}) for (sort keys %{$args});
  ImmichKiosk_Http($hash, {
    url      => "$base/?$q",
    hideurl  => 1,
    timeout  => 10,
    method   => "GET",
    hash     => $hash,
    fullyCmd => $cmd,
    next     => $next,
    callback => \&ImmichKiosk_FullyCallback,
  });
  return;
}
sub ImmichKiosk_FullyCallback {
  my ($param, $err, $data) = @_;
  my $hash = $param->{hash};
  my $name = $hash->{NAME};
  my $cmd  = $param->{fullyCmd};
  my $code = $param->{code} // 0;
  if ($err || $code != 200) {
    ImmichKiosk_Error($hash, "Fully", "$cmd failed: " . ($err ? "connection failed: $err" : "HTTP $code"));
    return;
  }
  my $res = eval { JSON::PP::decode_json($data) };
  if (ref($res) eq "HASH" && ($res->{status} // "") =~ /error/i) {
    # wrong password: Fully answers with status Error and a statustext
    ImmichKiosk_Error($hash, "Fully", "$cmd failed: " . ($res->{statustext} // "error") . " - check fullyPassword");
    return;
  }
  ImmichKiosk_ClearError($hash, "Fully");
  Log3($name, 4, ImmichKiosk_LogPrefix($name) . "Fully $cmd ok");
  $param->{next}->() if (ref($param->{next}) eq "CODE");
  return;
}
##############################################################################
# Helpers
##############################################################################
sub ImmichKiosk_Label {
  my ($e, $album) = @_;
  my $l = (ref($e) eq "HASH" && defined($e->{label}) && $e->{label} ne "") ? $e->{label} : $album;
  # comma is the list separator of albumLabelList
  $l =~ s/,//g;
  $l =~ s/^\s+|\s+$//g;
  return $l eq "" ? $album : $l;
}
sub ImmichKiosk_Normalize {
  my ($s) = @_;
  $s //= "";
  # bytes -> characters, so that umlauts count as letters and lc works for them
  $s = decode("UTF-8", $s) if (!utf8::is_utf8($s));
  $s =~ s/[^\p{L}\p{N}]+//g;
  return encode("UTF-8", lc($s));
}
sub ImmichKiosk_ResolveAlbum {
  # album name, label or normalized form -> album name; returns (name) or (undef, error)
  my ($hash, $arg) = @_;
  my $name = $hash->{NAME};
  my $a    = $hash->{helper}{albums} // {};
  $arg =~ s/^\s+|\s+$//g;
  return ($arg) if (exists($a->{$arg}));
  my @order = @{$hash->{helper}{order} // []};
  my @hit   = grep { ImmichKiosk_Label($a->{$_}, $_) eq $arg } @order;
  if (@hit == 1) {
    Log3($name, 4, ImmichKiosk_LogPrefix($name) . "album '$arg' resolved via label to $hit[0]");
    return ($hit[0]);
  }
  my $n = ImmichKiosk_Normalize($arg);
  return (undef, "unknown album '$arg'") if ($n eq "");
  # several labels may be identical after removing commas: fall through to the normalized comparison
  @hit = grep { ImmichKiosk_Normalize($_) eq $n || ImmichKiosk_Normalize(ImmichKiosk_Label($a->{$_}, $_)) eq $n } @order;
  if (@hit == 1) {
    Log3($name, 4, ImmichKiosk_LogPrefix($name) . "album '$arg' resolved via normalized name to $hit[0]");
    return ($hit[0]);
  }
  return (undef, "album '$arg' is ambiguous: " . join(", ", @hit)) if (@hit > 1);
  return (undef, "unknown album '$arg' - see reading albumList or albumLabelList");
}
sub ImmichKiosk_CleanName {
  my ($n) = @_;
  $n //= "";
  # remove emojis
  $n =~ s/[\x{1F000}-\x{1FAFF}\x{2600}-\x{27BF}\x{2B00}-\x{2BFF}\x{FE0F}\x{200D}\x{20E3}]//g;
  # remove setList separators
  $n =~ s/[,:]+//g;
  $n =~ s/^\s+|\s+$//g;
  # spaces -> "-", "Abu Dhabi 2024" -> "Abu-Dhabi-2024"
  $n =~ s/\s+/-/g;
  return encode("UTF-8", $n);
}
sub ImmichKiosk_Error {
  my ($hash, $src, $msg) = @_;
  my $name = $hash->{NAME};
  $msg = "$src: $msg";
  # log a repeated error only at verbose 4
  my $new = ReadingsVal($name, "lastError", "") ne $msg;
  Log3($name, $new ? 2 : 4, ImmichKiosk_LogPrefix($name) . "$msg");
  readingsSingleUpdate($hash, "lastError", $msg, 1) if ($new);
  return $msg;
}
sub ImmichKiosk_ClearError {
  my ($hash, $src) = @_;
  my $name = $hash->{NAME};
  # only clear errors of the same source (Immich / Fully)
  return if (ReadingsVal($name, "lastError", "") !~ /^\Q$src\E:/);
  Log3($name, 3, ImmichKiosk_LogPrefix($name) . "$src ok again");
  readingsDelete($hash, "lastError");
  return;
}
sub ImmichKiosk_HttpMsg {
  my ($param, $err, $data, $perm) = @_;
  return "connection to $param->{url} failed: $err" if ($err);
  my $code = $param->{code} // 0;
  my $res  = eval { JSON::PP::decode_json($data // "") };
  # Immich error responses contain a message field
  my $detail = (ref($res) eq "HASH" && defined($res->{message}) && !ref($res->{message})) ? " ($res->{message})" : "";
  return "HTTP 401 - apiKey invalid$detail" if ($code == 401);
  return "HTTP 403 - apiKey lacks permission $perm$detail" if ($code == 403);
  return "HTTP $code$detail";
}
sub ImmichKiosk_Http {
  my ($hash, $param) = @_;
  my $name = $hash->{NAME};
  my $cb   = $param->{callback};
  # HttpUtils logs URL and request header (incl. x-api-key) at loglevel+1 under the global verbose: keep secrets out of the log
  $param->{loglevel} = 6;
  $param->{ikStart}  = gettimeofday();
  $param->{callback} = sub {
    my ($p, $err, $data) = @_;
    ImmichKiosk_LogMasked($hash, 4, sprintf("response %s: %s, %.2fs, %d bytes", $p->{url},
      $err ? "error $err" : "HTTP " . ($p->{code} // "?"), gettimeofday() - $p->{ikStart}, length($data // "")));
    ImmichKiosk_LogMasked($hash, 5, "response body: " . ImmichKiosk_Trunc($data));
    $cb->($p, $err, $data);
  };
  ImmichKiosk_LogMasked($hash, 4, "request " . ($param->{method} // "GET") . " $param->{url}");
  ImmichKiosk_LogMasked($hash, 5, "request body: $param->{data}") if (defined($param->{data}));
  HttpUtils_NonblockingGet($param);
  return;
}
sub ImmichKiosk_LogPrefix {
  my ($name) = @_;
  my $p = AttrVal($name, "logEntryPrefix", "none");
  return "$name: " if ($p eq "none" || $p eq "");
  # modern: picture frame emoji (U+1F5BC U+FE0F) as UTF-8 bytes
  return "\xF0\x9F\x96\xBC\xEF\xB8\x8F $name: " if ($p eq "modern");
  return "$p $name: ";
}
sub ImmichKiosk_LogMasked {
  my ($hash, $lvl, $msg) = @_;
  my $name = $hash->{NAME};
  # check the level first: masking reads the KeyValueStore
  return if ($lvl > AttrVal($name, "verbose", AttrVal("global", "verbose", 3)));
  for my $k (qw(apiKey kioskPassword fullyPassword)) {
    my $v = ImmichKiosk_GetSecret($hash, $k);
    next if (!defined($v) || $v eq "");
    # plain, URL-encoded and double-encoded (kiosk URL inside the Fully URL)
    my $e1 = ImmichKiosk_UrlEnc($v);
    my $e2 = ImmichKiosk_UrlEnc($e1);
    $msg =~ s/\Q$_\E/***/g for ($v, $e1, $e2);
  }
  $msg =~ s/(password=)[^&\s:]*/$1***/gi;
  $msg =~ s/(password%3D)(?:(?!%26)[^&\s])*/$1***/gi;
  $msg =~ s/(x-api-key:\s*)\S+/$1***/gi;
  Log3($name, $lvl, ImmichKiosk_LogPrefix($name) . "$msg");
  return;
}
sub ImmichKiosk_Trunc {
  my ($s) = @_;
  $s //= "";
  return length($s) > 500 ? substr($s, 0, 500) . "... (" . length($s) . " bytes)" : $s;
}
sub ImmichKiosk_UrlEnc {
  my ($s) = @_;
  $s //= "";
  $s =~ s/([^A-Za-z0-9\-_.~])/sprintf("%%%02X", ord($1))/ge;
  return $s;
}
sub ImmichKiosk_SetSecret {
  my ($hash, $key, $val) = @_;
  return setKeyValue("ImmichKiosk_$hash->{NAME}_$key", $val);
}
sub ImmichKiosk_GetSecret {
  my ($hash, $key) = @_;
  my ($err, $val) = getKeyValue("ImmichKiosk_$hash->{NAME}_$key");
  return $err ? undef : $val;
}
1;
=pod
=item device
=item summary remote control for immich-kiosk photo frames from FHEM
=item summary_DE Fernsteuerung von immich-kiosk-Bilderrahmen aus FHEM
=begin html

<a id="ImmichKiosk"></a>
<b>Module:</b> 70_ImmichKiosk.pm <b>Maintainer:</b> binford6000 <b>Forum:</b> <a href="https://forum.fhem.de/index.php?topic=145917.0">Multimedia</a><br>
<h3>&#x1F5BC;&#xFE0F; ImmichKiosk &ndash; remote control for immich-kiosk photo frames from FHEM</h3>
<ul>
  <u><b>Controls immich-kiosk: albums, people, favorites and star rating, automatic rotation, offline mode, image
  navigation and rating via Fully Kiosk Browser</b></u><br>
  The module 70_ImmichKiosk.pm controls an <a href="https://github.com/damongolding/immich-kiosk">immich-kiosk</a> slideshow.
  Albums are read from the Immich API; the selected album is passed to immich-kiosk as URL parameter,
  so the kiosk configuration file is never modified. Optionally the URL is sent to a
  Fully Kiosk Browser via its REST API.<br>
  Source: <a href="https://github.com/binford6000/fhem-immichkiosk">github.com/binford6000/fhem-immichkiosk</a><br>
  &#x2139;&#xFE0F; The module is developed with &#x2734;&#xFE0F; LLM assistance.
  It is tested in the maintainer's own setup, both on a hardware photo frame with Fully integration and in various browsers;
  &#x26A0;&#xFE0F; use at your own risk.<br><br>
  <a id="ImmichKiosk-define"></a>
  <b>Define</b>
  <ul>
    <code>define &lt;name&gt; ImmichKiosk &lt;immich-url&gt; &lt;kiosk-url&gt;</code><br>
    Example: <code>define kiosk ImmichKiosk http://immich.lan:2283 http://kiosk.lan:3000</code><br>
    Afterwards set the Immich API key:
    <code>set kiosk apiKey &lt;key&gt;</code>
  </ul><br>
  <a id="ImmichKiosk-set"></a>
  <b>Set</b>
  <ul>
    <li><a id="ImmichKiosk-set-album"></a><code>album &lt;name&gt;</code><br>
      Selects an album or virtual album. Stops a running rotation.<br>
      Besides the album name, the label (original Immich name, see reading albumLabelList) is accepted,
      e.g. <code>set kiosk album &#x1F3CE;&#xFE0F; Porsche Museum</code>. If neither matches exactly, the value is
      compared with letters and digits only, case-insensitive, so <code>porsche museum</code> also selects
      Porsche-Museum. Ambiguous or unknown values return an error.</li>
    <li><a id="ImmichKiosk-set-nextAlbum"></a><a id="ImmichKiosk-set-prevAlbum"></a><code>nextAlbum</code>, <code>prevAlbum</code><br>
      Without rotation: steps through the album list. With rotation: steps within the rotation.</li>
    <li><a id="ImmichKiosk-set-rotation"></a><code>rotation on|off</code><br>
      Automatic album rotation over all real albums (no virtual albums, no rotationExclude).
      <code>on</code> keeps the current album if it is part of the rotation.
      Display time per album: slides &times; (imageDuration + imageBuffer), limited by rotationMax.</li>
    <li><a id="ImmichKiosk-set-reread"></a><code>reread</code><br>
      Reloads the album list from Immich.</li>
    <li><a id="ImmichKiosk-set-apiKey"></a><code>apiKey &lt;key&gt;</code><br>
      Immich API key (Immich: Account Settings &rarr; API Keys). Required to read albums.
      Minimum permissions: <code>album.read</code> (album list) and <code>asset.read</code>
      (image orientation for the layout calculation and image count of favorites, people and star rating).
      Optional: <code>person.read</code>, only needed for people (virtualAlbums with @, excludePeople, get people).
      A separate key for this module is recommended, independent of the key used by immich-kiosk.
      No write permissions are needed: addToFavorites / removeFromFavorites, rating and clearRating are executed
      by immich-kiosk with its own API key (kiosk config), not by this module.
      Stored in the FHEM KeyValueStore; without argument the value is deleted.</li>
    <li><a id="ImmichKiosk-set-kioskPassword"></a><code>kioskPassword &lt;pw&gt;</code><br>
      Only needed if immich-kiosk is protected with a password (<code>password</code> option in the
      kiosk config.yaml). immich-kiosk then expects it as URL parameter password; the module appends it to the
      URL sent to Fully. It is not shown in reading url.
      Stored in the FHEM KeyValueStore; without argument the value is deleted.</li>
    <li><a id="ImmichKiosk-set-fullyPassword"></a><code>fullyPassword &lt;pw&gt;</code><br>
      Password of the Fully Kiosk Browser Remote Administration. Only needed with attribute fullyUrl.
      Stored in the FHEM KeyValueStore; without argument the value is deleted.</li>
    <li><a id="ImmichKiosk-set-nextImage"></a><a id="ImmichKiosk-set-prevImage"></a><a id="ImmichKiosk-set-addToFavorites"></a><a id="ImmichKiosk-set-removeFromFavorites"></a><code>nextImage</code>, <code>prevImage</code>,
      <code>addToFavorites</code>, <code>removeFromFavorites</code><br>
      Only with attribute fullyUrl: clicks the corresponding kiosk control via Fully JavaScript injection.
      addToFavorites / removeFromFavorites use the like button of the kiosk more-info overlay; the favorite is
      set in Immich by immich-kiosk with its own API key, which needs the corresponding permission.</li>
    <li><a id="ImmichKiosk-set-rating"></a><a id="ImmichKiosk-set-clearRating"></a><code>rating 1|2|3|4|5</code>, <code>clearRating</code><br>
      Only with attribute fullyUrl: sets the star rating (1 to 5 stars) of the current image or removes it,
      by clicking the stars / the clear button in the kiosk more-info overlay via Fully JavaScript injection.
      Like the favorite, the rating is written to Immich by immich-kiosk with its own API key
      (permission <code>asset.update</code>).<br>
      Requirements: kiosk option <code>more_info.show.rating</code> (default true), no kiosk offline mode.
      To show only rated images, use the kiosk option <code>rating</code> (e.g. URL parameter
      <code>rating=5</code> via urlParams); it only filters and does not set anything.<br>
      Note: Immich additionally writes the rating to an XMP sidecar file (&lt;image&gt;.xmp) next to the
      original. For an external library this requires write access to the library path, otherwise the
      sidecar job fails (the rating is still stored in the Immich database).<br>
      In split view the rating applies to the first image.</li>
    <li><a id="ImmichKiosk-set-offlineMode"></a><code>offlineMode on|off</code><br>
      Switches the display to the
      <a href="https://docs.immichkiosk.app/configuration/offline-mode/">immich-kiosk offline mode</a>:
      immich-kiosk shows images it has downloaded before, Immich does not need to be reachable for that.
      <code>on</code> adds the URL parameter <code>use_offline_mode=true</code> and, with attribute offlineAlbum,
      the parameter(s) of that album; without offlineAlbum no album parameter is sent (kiosk config applies).
      A running rotation is stopped and resumed by <code>off</code> (unless it was switched off in the meantime).
      The readings album, albumId and albumLabel show the offline album (without offlineAlbum: <code>offline</code>);
      <code>off</code> loads the album from before the offline mode again (online URL).
      Setting the mode that is already active does nothing (no reload of the display).<br>
      While offline: state is <code>offline</code>; album, nextAlbum, prevAlbum, rotation on, addToFavorites,
      removeFromFavorites, rating and clearRating return an error (immich-kiosk has no like/hide buttons in
      offline mode); nextImage / prevImage work.<br>
      Requirements on the kiosk side:
      <ul>
        <li>config.yaml: <code>offline_mode: enabled: true</code>, optional <code>number_of_assets</code> (default 100),
          <code>max_size</code>, <code>parallel_downloads</code>, <code>expiration_hours</code> (default 0 = never)</li>
        <li>Docker volume for the cache, e.g. <code>./offline-assets:/offline-assets</code>, writable for the container
          user (UID:GID 65532:65532)</li>
      </ul>
      Behaviour of immich-kiosk: the directory is a cache that immich-kiosk fills itself
      (one compressed file per slide, image data included; do not put image files there).
      If it is empty, the first offline request starts the download with the parameters of that request
      (album, layout etc.) and shows a download message meanwhile.
      Existing files are kept until <code>expiration_hours</code> is reached (deleted only if Immich is
      reachable then) or until they are deleted manually - a changed offlineAlbum or layout only takes
      effect after that. Videos and memories are not stored.</li>
  </ul><br>
  <a id="ImmichKiosk-get"></a>
  <b>Get</b>
  <ul>
    <li><a id="ImmichKiosk-get-albums"></a><code>albums</code><br>
      Lists all albums with asset count and ID(s).</li>
    <li><a id="ImmichKiosk-get-people"></a><code>people</code><br>
      Lists all named persons from Immich with their ID (requires permission person.read).
      Persons hidden in Immich are marked (hidden) - usable only in excludePeople.</li>
  </ul><br>
  <a id="ImmichKiosk-attr"></a>
  <b>Attributes</b>
  <ul>
    <li><a id="ImmichKiosk-attr-disable"></a><code>disable 0|1</code></li>
    <li><a id="ImmichKiosk-attr-imageDuration"></a><code>imageDuration &lt;seconds&gt;</code><br>
      Display time per slide. Passed as URL parameter duration and used for the rotation time.
      Unset: no URL parameter (kiosk config applies), rotation is calculated with 60 seconds
      (kiosk default). If the kiosk config uses a different duration, set this attribute accordingly.</li>
    <li><a id="ImmichKiosk-attr-imageBuffer"></a><code>imageBuffer &lt;seconds&gt;</code><br>
      Additional time per slide for transitions and loading. Default: 0.</li>
    <li><a id="ImmichKiosk-attr-layout"></a><code>layout single|portrait|landscape|splitview|splitview-landscape</code><br>
      Kiosk layout. Passed as URL parameter layout and used to calculate the number of slides per album
      (albumSlides, albumDuration, rotationDuration, rotationUntil). Image orientation is determined via EXIF from Immich:
      <ul>
        <li>single: every asset is one slide</li>
        <li>portrait / landscape: only portrait / landscape images</li>
        <li>splitview: landscape + square + half of the portrait images</li>
        <li>splitview-landscape: portrait + square + half of the landscape images</li>
      </ul>
      Unset: no URL parameter (kiosk config applies), calculated like single.
      Note: kiosk switches splitview to splitview-landscape on devices in portrait orientation;
      the module cannot detect this.</li>
    <li><a id="ImmichKiosk-attr-splitviewSource"></a><code>splitviewSource same|random</code><br>
      Source of the second image in splitview / splitview-landscape (requires immich-kiosk 0.48.0 or newer).
      Passed as URL parameter splitview_source.
      <ul>
        <li>same: both images from the same album or person (kiosk default)</li>
        <li>random: the second image may come from another album or person of the current selection
          (only relevant for virtual albums with several albums or persons)</li>
      </ul>
      Unset: no URL parameter (kiosk config applies). Does not affect the slide calculation.</li>
    <li><a id="ImmichKiosk-attr-showProgressBar"></a><code>showProgressBar 0|1</code><br>
      Progress bar showing the remaining display time of the current image. Passed as URL parameter show_progress_bar.
      Unset: no URL parameter (kiosk config applies, kiosk default: off).<br>
      The colour is not a kiosk option; it can be changed in the kiosk custom CSS, e.g.
      <code>.progress--bar { background-color: #e5006d !important; }</code></li>
    <li><a id="ImmichKiosk-attr-progressBarPosition"></a><code>progressBarPosition top|bottom</code><br>
      Position of the progress bar. Passed as URL parameter progress_bar_position.
      Unset: no URL parameter (kiosk config applies, kiosk default: top).</li>
    <li><a id="ImmichKiosk-attr-transition"></a><code>transition none|fade|cross-fade|slide-*|push-*</code><br>
      Transition between images: none, fade, cross-fade, slide-up|right|down|left|random, push-up|right|down|left|random.
      Passed as URL parameter transition. Unset: no URL parameter (kiosk config applies, kiosk default: none).
      The duration of a transition can be set via urlParams, e.g. <code>fade_transition_duration=2</code>.</li>
    <li><a id="ImmichKiosk-attr-rotationExclude"></a><code>rotationExclude &lt;album&gt; ...</code><br>
      Albums skipped by rotation.<br>
      Separator: comma or whitespace.</li>
    <li><a id="ImmichKiosk-attr-rotationMax"></a><code>rotationMax &lt;seconds&gt;</code><br>
      Maximum display time per album. 0 or unset: unlimited.</li>
    <li><a id="ImmichKiosk-attr-rotationRetry"></a><code>rotationRetry &lt;seconds&gt;</code><br>
      Retry interval if Immich does not answer. Default: 300.</li>
    <li><a id="ImmichKiosk-attr-progressInterval"></a><code>progressInterval &lt;seconds&gt;</code><br>
      Update interval of rotationProgress. 0 = off. Default: 300.</li>
    <li><a id="ImmichKiosk-attr-albumOrder"></a><code>albumOrder &lt;album&gt; ...</code><br>
      Albums listed first in this order, the rest follows alphabetically.<br>
      Separator: comma or whitespace.</li>
    <li><a id="ImmichKiosk-attr-albumExclude"></a><code>albumExclude &lt;album&gt; ...</code><br>
      Albums hidden completely.<br>
      Separator: comma or whitespace.</li>
    <li><a id="ImmichKiosk-attr-virtualAlbums"></a><code>virtualAlbums &lt;name&gt;=&lt;album&gt;,&lt;album&gt; ...</code><br>
      Combines albums into one entry. Members are album names (prefix match, e.g. Istanbul matches
      Istanbul-2026) or album IDs. A single kiosk keyword (all, owned, shared, favorites) is also possible.
      Example: <code>Favourites=favorites Holidays=Turkey-2026,Istanbul,Barcelona</code><br>
      People (names from <code>get people</code>, prefixed with @): <code>@a,@b</code> shows images with any of the
      persons, <code>@a+@b</code> only images showing all of them together (kiosk require_all_people).
      People cannot be mixed with albums in one entry. Requires permission person.read for the module's key;
      immich-kiosk itself needs person.statistics for its own key.
      Example: <code>Kids=@Hannah,@Toni KidsTogether=@Hannah+@Toni</code><br>
      Star rating: <code>rating:1</code> to <code>rating:5</code> shows all images with exactly this number of stars
      (kiosk URL parameter rating), always up to date without an Immich album. Cannot be mixed with albums.
      Example: <code>Allstars=rating:5</code><br>
      Separator: entries by whitespace, members within an entry by comma (people: comma or +);
      no whitespace inside an entry.</li>
    <li><a id="ImmichKiosk-attr-excludePeople"></a><code>excludePeople &lt;person&gt;,&lt;person&gt; ...</code><br>
      Images showing one of these persons are never shown (kiosk exclude_person), for albums and people alike.
      Names from <code>get people</code> (optionally prefixed with @, persons hidden in Immich included) or person IDs.
      albumImages / albumSlides do not take this into account.<br>
      Separator: comma or whitespace.</li>
    <li><a id="ImmichKiosk-attr-albumLabels"></a><code>albumLabels &lt;album&gt;=&lt;label&gt;,&lt;album&gt;=&lt;label&gt; ...</code><br>
      Own labels (readings albumLabel / albumLabelList), mainly for virtual albums, which otherwise use their name.
      Also overrides the Immich name of real albums.
      Example: <code>Favoriten=&#x1FA75; Favoriten,Porsche-Museum=&#x1F3CE;&#xFE0F; Porsche Museum</code><br>
      Separator: comma or newline; labels may contain spaces, but no comma.</li>
    <li><a id="ImmichKiosk-attr-albumRefreshInterval"></a><code>albumRefreshInterval &lt;seconds&gt;</code><br>
      Periodic reread of the album list. 0 = off. Default: 86400 (once a day).
      Every rotation step rereads anyway.</li>
    <li><a id="ImmichKiosk-attr-urlParams"></a><code>urlParams &lt;params&gt;</code><br>
      Additional static URL parameters, e.g. <code>image_fit=cover&amp;transition=fade</code><br>
      Separator: &amp; (as in a URL).</li>
    <li><a id="ImmichKiosk-attr-fullyUrl"></a><code>fullyUrl &lt;url&gt;</code><br>
      Fully Kiosk Browser REST endpoint, e.g. <code>http://10.3.3.50:2323</code>.
      If set, the kiosk URL is stored as Fully start URL and loaded, and the commands nextImage, prevImage,
      addToFavorites, removeFromFavorites, rating and clearRating become available.</li>
    <li><a id="ImmichKiosk-attr-offlineAlbum"></a><code>offlineAlbum &lt;album&gt;</code><br>
      Album (name or label as with set album, also a virtual album) whose images immich-kiosk downloads for
      offlineMode. Unset: no album parameter, the kiosk config decides.
      Changing it while offline sends the new URL; the kiosk cache keeps the old images until it expires or
      is emptied (see offlineMode).</li>
    <li><a id="ImmichKiosk-attr-logEntryPrefix"></a><code>logEntryPrefix none|modern|&lt;text&gt;</code><br>
      Prefix for the module's log entries. Default: none.<br>
      <code>none</code>: <code>immichkiosk: loading album Favoriten</code><br>
      <code>modern</code>: <code>&#x1F5BC;&#xFE0F; immichkiosk: loading album Favoriten</code><br>
      <code>&lt;text&gt;</code>: any text (also emojis), e.g. <code>attr immichkiosk logEntryPrefix [Kiosk]</code> gives
      <code>[Kiosk] immichkiosk: loading album Favoriten</code></li>
  </ul><br>
  <b>FHEMApp</b>
  <ul>
    Album menu with labels, the active album highlighted (panel element of the device):<br>
    <code>"menu": ["dev-albumLabelList::%s:set dev album %v"]</code><br>
    <code>"current": ["dev-albumLabel::%s:success"]</code>
  </ul><br>
  <b>Logging</b>
  <ul>
    <code>attr &lt;name&gt; verbose 4</code>: program flow (set/get/attr, requests with HTTP status and duration,
    timers, rotation decisions, album list summary).<br>
    <code>attr &lt;name&gt; verbose 5</code>: additionally request and response bodies (truncated to 500 characters).<br>
    API key and passwords are always masked as ***, so logs can be posted as they are.
  </ul><br>
  <a id="ImmichKiosk-readings"></a>
  <b>Readings</b>
  <ul>
    <li><code>state</code> - current album; defined / ready before the first selection, offline in offline mode,
      disabled if disabled</li>
    <li><code>lastError</code> - last error, prefixed with its source (Immich: / Fully:), e.g. missing apiKey,
      invalid apiKey (HTTP 401), missing permission (HTTP 403), connection errors, wrong fullyPassword.
      Deleted again after the next successful request to the same source.</li>
    <li><code>album</code> - selected album; in offline mode the offline album or offline</li>
    <li><code>albumId</code> - Immich album ID(s), kiosk keyword or rating:&lt;n&gt; of the selected album</li>
    <li><code>albumImages</code> - number of assets of the selected album; favorites / people / star rating: number of matching images;
      - for the kiosk keywords all, owned, shared</li>
    <li><code>albumSlides</code> - number of slides of the selected album according to attribute layout</li>
    <li><code>albumDuration</code> - time (HH:MM) to show all slides of the selected album once:
      albumSlides &times; (imageDuration + imageBuffer); independent of rotation</li>
    <li><code>albumList</code> - all selectable albums in list order</li>
    <li><code>albumLabelList</code> - labels of all albums (original Immich names incl. emojis, commas removed),
      same order as albumList; virtual albums use their name unless set via albumLabels</li>
    <li><code>albumLabel</code> - label of the selected album</li>
    <li><code>albumCount</code> - number of selectable albums</li>
    <li><code>peopleList</code> - names of all named, not hidden persons from Immich (for virtualAlbums / excludePeople; hidden ones only via get people)</li>
    <li><code>url</code> - kiosk URL of the selected album (in offline mode: the offline URL), without password</li>
    <li><code>lastReread</code> - time of the last successful album reread</li>
    <li><code>lastCommand</code> - last command sent to Fully (nextImage, prevImage, addToFavorites, removeFromFavorites, rating &lt;n&gt;, clearRating)</li>
    <li><code>offlineMode</code> - on | off</li>
    <li><code>rotation</code> - on | off</li>
    <li><code>rotationAlbum</code> - album currently shown by the rotation</li>
    <li><code>rotationUntil</code> - time (HH:MM) of the next album change, - if off</li>
    <li><code>rotationDuration</code> - effective display time of the rotation album (HH:MM): albumDuration,
      limited by rotationMax; - if off</li>
    <li><code>rotationProgress</code> - progress of the rotation album in percent (0-100)</li>
    <li>hidden: <code>.albumData</code> - JSON with all albums incl. original Immich names (label),
      e.g. for menus; <code>.rotationLast</code>, <code>.rotationStartTs</code>,
      <code>.rotationUntilTs</code> - internal rotation state, used to resume after restart;
      <code>.offlineRotation</code> - rotation was running before offline mode;
      <code>.offlineReturn</code> - album before offline mode</li>
  </ul>
</ul>

=end html
=begin html_DE

<a id="ImmichKiosk"></a>
<b>Module:</b> 70_ImmichKiosk.pm <b>Maintainer:</b> binford6000 <b>Forum:</b> <a href="https://forum.fhem.de/index.php?topic=145917.0">Multimedia</a><br>
<h3>&#x1F5BC;&#xFE0F; ImmichKiosk &ndash; Fernsteuerung f&uuml;r immich-kiosk Bilderrahmen aus FHEM</h3>
<ul>
  <u><b>Steuert immich-kiosk: Alben, Personen, Favoriten und Sternebewertung, automatische Rotation, Offline-Mode,
  Bildsteuerung und Bewertung &uuml;ber Fully Kiosk Browser</b></u><br>
  Das Modul 70_ImmichKiosk.pm steuert eine <a href="https://github.com/damongolding/immich-kiosk">immich-kiosk</a>-Diashow.
  Die Alben werden &uuml;ber die Immich-API gelesen; das gew&auml;hlte Album wird immich-kiosk als URL-Parameter
  &uuml;bergeben, die Konfigurationsdatei des Kiosk wird nie ver&auml;ndert. Optional wird die URL per REST-API
  an einen Fully Kiosk Browser gesendet.<br>
  Quelle: <a href="https://github.com/binford6000/fhem-immichkiosk">github.com/binford6000/fhem-immichkiosk</a><br>
  &#x2139;&#xFE0F; Das Modul wird mit &#x2734;&#xFE0F; LLM-Unterst&uuml;tzung entwickelt.
  Es ist im eigenen Setup des Maintainers sowohl auf einem Hardware-Bilderrahmen mit Fully-Integration als auch in diversen Browsern getestet;
  &#x26A0;&#xFE0F; Nutzung auf eigene Gefahr.<br><br>
  <a id="ImmichKiosk-define"></a>
  <b>Define</b>
  <ul>
    <code>define &lt;name&gt; ImmichKiosk &lt;immich-url&gt; &lt;kiosk-url&gt;</code><br>
    Beispiel: <code>define kiosk ImmichKiosk http://immich.lan:2283 http://kiosk.lan:3000</code><br>
    Danach den Immich-API-Key setzen:
    <code>set kiosk apiKey &lt;key&gt;</code>
  </ul><br>
  <a id="ImmichKiosk-set"></a>
  <b>Set</b>
  <ul>
    <li><a id="ImmichKiosk-set-album"></a><code>album &lt;name&gt;</code><br>
      W&auml;hlt ein Album oder virtuelles Album. Stoppt eine laufende Rotation.<br>
      Neben dem Albumnamen wird auch das Label (Original-Name aus Immich, siehe Reading albumLabelList) akzeptiert,
      z.B. <code>set kiosk album &#x1F3CE;&#xFE0F; Porsche Museum</code>. Passt keins von beiden exakt, wird nur anhand
      von Buchstaben und Ziffern ohne Gro&szlig;-/Kleinschreibung verglichen, <code>porsche museum</code> w&auml;hlt also
      ebenfalls Porsche-Museum. Mehrdeutige oder unbekannte Werte liefern eine Fehlermeldung.</li>
    <li><a id="ImmichKiosk-set-nextAlbum"></a><a id="ImmichKiosk-set-prevAlbum"></a><code>nextAlbum</code>, <code>prevAlbum</code><br>
      Ohne Rotation: bl&auml;ttert durch die Albumliste. Mit Rotation: bl&auml;ttert innerhalb der Rotation.</li>
    <li><a id="ImmichKiosk-set-rotation"></a><code>rotation on|off</code><br>
      Automatische Album-Rotation &uuml;ber alle echten Alben (ohne virtuelle Alben und rotationExclude).
      <code>on</code> beh&auml;lt das aktuelle Album, wenn es Teil der Rotation ist.
      Anzeigedauer je Album: Slides &times; (imageDuration + imageBuffer), begrenzt durch rotationMax.</li>
    <li><a id="ImmichKiosk-set-reread"></a><code>reread</code><br>
      L&auml;dt die Albumliste neu aus Immich.</li>
    <li><a id="ImmichKiosk-set-apiKey"></a><code>apiKey &lt;key&gt;</code><br>
      Immich-API-Key (Immich: Kontoeinstellungen &rarr; API-Schl&uuml;ssel). Wird zum Einlesen der Alben ben&ouml;tigt.
      Mindestberechtigungen: <code>album.read</code> (Albumliste) und <code>asset.read</code>
      (Bildausrichtung f&uuml;r die Layout-Berechnung und Bildanzahl der Favoriten, Personen und Sternebewertung).
      Optional: <code>person.read</code>, nur f&uuml;r Personen n&ouml;tig (virtualAlbums mit @, excludePeople, get people).
      Empfohlen ist ein eigener Key f&uuml;r das Modul, unabh&auml;ngig vom Key von immich-kiosk.
      Schreibrechte sind nicht n&ouml;tig: addToFavorites / removeFromFavorites, rating und clearRating f&uuml;hrt
      immich-kiosk mit seinem eigenen API-Key (Kiosk-Konfiguration) aus, nicht dieses Modul.
      Wird im FHEM-KeyValueStore gespeichert; ohne Argument wird der Wert gel&ouml;scht.</li>
    <li><a id="ImmichKiosk-set-kioskPassword"></a><code>kioskPassword &lt;pw&gt;</code><br>
      Nur n&ouml;tig, wenn immich-kiosk mit einem Passwort gesch&uuml;tzt ist (<code>password</code> Option in der
      Kiosk config.yaml). immich-kiosk erwartet es dann als URL-Parameter password; das Modul h&auml;ngt es an die
      an Fully gesendete URL an. Im Reading url erscheint es nicht.
      Wird im FHEM-KeyValueStore gespeichert; ohne Argument wird der Wert gel&ouml;scht.</li>
    <li><a id="ImmichKiosk-set-fullyPassword"></a><code>fullyPassword &lt;pw&gt;</code><br>
      Passwort der Remote Administration des Fully Kiosk Browser. Nur n&ouml;tig mit Attribut fullyUrl.
      Wird im FHEM-KeyValueStore gespeichert; ohne Argument wird der Wert gel&ouml;scht.</li>
    <li><a id="ImmichKiosk-set-nextImage"></a><a id="ImmichKiosk-set-prevImage"></a><a id="ImmichKiosk-set-addToFavorites"></a><a id="ImmichKiosk-set-removeFromFavorites"></a><code>nextImage</code>, <code>prevImage</code>,
      <code>addToFavorites</code>, <code>removeFromFavorites</code><br>
      Nur mit Attribut fullyUrl: klickt das jeweilige Bedienelement des Kiosk per Fully-JavaScript-Injection.
      addToFavorites / removeFromFavorites nutzen den Like-Button im More-Info-Overlay des Kiosk; den Favoriten
      setzt immich-kiosk mit seinem eigenen API-Key in Immich, der daf&uuml;r die entsprechende Berechtigung braucht.</li>
    <li><a id="ImmichKiosk-set-rating"></a><a id="ImmichKiosk-set-clearRating"></a><code>rating 1|2|3|4|5</code>, <code>clearRating</code><br>
      Nur mit Attribut fullyUrl: setzt die Sternebewertung (1 bis 5 Sterne) des aktuellen Bildes bzw. entfernt sie,
      indem per Fully-JavaScript-Injection die Sterne bzw. der L&ouml;schen-Button im More-Info-Overlay des Kiosk
      geklickt werden. Wie beim Favoriten schreibt immich-kiosk die Bewertung mit seinem eigenen API-Key in Immich
      (Berechtigung <code>asset.update</code>).<br>
      Voraussetzungen: Kiosk-Option <code>more_info.show.rating</code> (Standard true), kein Kiosk-Offline-Mode.
      Um nur bewertete Bilder anzuzeigen, dient die Kiosk-Option <code>rating</code> (z.B. URL-Parameter
      <code>rating=5</code> &uuml;ber urlParams); sie filtert nur und setzt nichts.<br>
      Hinweis: Immich schreibt die Bewertung zus&auml;tzlich in eine XMP-Sidecar-Datei (&lt;Bild&gt;.xmp) neben das
      Original. Bei einer externen Bibliothek braucht das Schreibzugriff auf den Bibliothekspfad, sonst schl&auml;gt
      der Sidecar-Job fehl (die Bewertung steht trotzdem in der Immich-Datenbank).<br>
      In der Split-View gilt die Bewertung f&uuml;r das erste Bild.</li>
    <li><a id="ImmichKiosk-set-offlineMode"></a><code>offlineMode on|off</code><br>
      Schaltet die Anzeige in den
      <a href="https://docs.immichkiosk.app/configuration/offline-mode/">Offline-Mode von immich-kiosk</a>:
      immich-kiosk zeigt vorher heruntergeladene Bilder, Immich muss daf&uuml;r nicht erreichbar sein.
      <code>on</code> h&auml;ngt den URL-Parameter <code>use_offline_mode=true</code> an und, mit Attribut offlineAlbum,
      den/die Parameter dieses Albums; ohne offlineAlbum wird kein Album-Parameter gesendet (Kiosk-Konfiguration gilt).
      Eine laufende Rotation wird gestoppt und mit <code>off</code> fortgesetzt (sofern sie nicht zwischenzeitlich
      ausgeschaltet wurde). Die Readings album, albumId und albumLabel zeigen das Offline-Album (ohne offlineAlbum:
      <code>offline</code>); <code>off</code> l&auml;dt wieder das Album von vor dem Offline-Mode (Online-URL).
      Wird der bereits aktive Modus gesetzt, passiert nichts (kein Neuladen der Anzeige).<br>
      W&auml;hrend offline: state ist <code>offline</code>; album, nextAlbum, prevAlbum, rotation on, addToFavorites,
      removeFromFavorites, rating und clearRating liefern einen Fehler (immich-kiosk hat im Offline-Mode keine
      Like-/Hide-Buttons); nextImage / prevImage funktionieren.<br>
      Voraussetzungen auf Kiosk-Seite:
      <ul>
        <li>config.yaml: <code>offline_mode: enabled: true</code>, optional <code>number_of_assets</code> (Standard 100),
          <code>max_size</code>, <code>parallel_downloads</code>, <code>expiration_hours</code> (Standard 0 = nie)</li>
        <li>Docker-Volume f&uuml;r den Cache, z.B. <code>./offline-assets:/offline-assets</code>, beschreibbar f&uuml;r den
          Container-Benutzer (UID:GID 65532:65532)</li>
      </ul>
      Verhalten von immich-kiosk: das Verzeichnis ist ein Cache, den immich-kiosk selbst f&uuml;llt
      (eine komprimierte Datei pro Slide inkl. Bilddaten; keine Bilddateien dort ablegen).
      Ist es leer, startet die erste Offline-Anfrage den Download mit den Parametern dieser Anfrage
      (Album, Layout usw.) und zeigt solange eine Download-Meldung.
      Vorhandene Dateien bleiben bis <code>expiration_hours</code> erreicht ist (gel&ouml;scht wird nur, wenn Immich dann
      erreichbar ist) oder bis sie manuell gel&ouml;scht werden - ein ge&auml;ndertes offlineAlbum oder Layout wirkt erst
      danach. Videos und Erinnerungen werden nicht gespeichert.</li>
  </ul><br>
  <a id="ImmichKiosk-get"></a>
  <b>Get</b>
  <ul>
    <li><a id="ImmichKiosk-get-albums"></a><code>albums</code><br>
      Listet alle Alben mit Bildanzahl und ID(s).</li>
    <li><a id="ImmichKiosk-get-people"></a><code>people</code><br>
      Listet alle benannten Personen aus Immich mit ihrer ID (ben&ouml;tigt die Berechtigung person.read).
      In Immich ausgeblendete Personen sind mit (hidden) markiert - nur in excludePeople verwendbar.</li>
  </ul><br>
  <a id="ImmichKiosk-attr"></a>
  <b>Attribute</b>
  <ul>
    <li><a id="ImmichKiosk-attr-disable"></a><code>disable 0|1</code></li>
    <li><a id="ImmichKiosk-attr-imageDuration"></a><code>imageDuration &lt;Sekunden&gt;</code><br>
      Anzeigedauer pro Slide. Wird als URL-Parameter duration &uuml;bergeben und f&uuml;r die Rotationsdauer genutzt.
      Nicht gesetzt: kein URL-Parameter (es gilt die Kiosk-Konfiguration), die Rotation wird mit 60 Sekunden
      berechnet (Kiosk-Standard). Nutzt die Kiosk-Konfiguration eine andere Dauer, das Attribut entsprechend setzen.</li>
    <li><a id="ImmichKiosk-attr-imageBuffer"></a><code>imageBuffer &lt;Sekunden&gt;</code><br>
      Zuschlag pro Slide f&uuml;r &Uuml;bergang und Ladezeit. Standard: 0.</li>
    <li><a id="ImmichKiosk-attr-layout"></a><code>layout single|portrait|landscape|splitview|splitview-landscape</code><br>
      Kiosk-Layout. Wird als URL-Parameter layout &uuml;bergeben und f&uuml;r die Berechnung der Slides je Album
      genutzt (albumSlides, albumDuration, rotationDuration, rotationUntil). Die Bildausrichtung wird per EXIF aus Immich ermittelt:
      <ul>
        <li>single: jedes Bild ist eine Slide</li>
        <li>portrait / landscape: nur Hoch- / Querformat-Bilder</li>
        <li>splitview: Querformat + Quadrat + die H&auml;lfte der Hochformat-Bilder</li>
        <li>splitview-landscape: Hochformat + Quadrat + die H&auml;lfte der Querformat-Bilder</li>
      </ul>
      Nicht gesetzt: kein URL-Parameter (es gilt die Kiosk-Konfiguration), Berechnung wie single.
      Hinweis: Kiosk schaltet splitview auf Ger&auml;ten im Hochformat auf splitview-landscape um;
      das kann das Modul nicht erkennen.</li>
    <li><a id="ImmichKiosk-attr-splitviewSource"></a><code>splitviewSource same|random</code><br>
      Herkunft des zweiten Bildes bei splitview / splitview-landscape (erfordert immich-kiosk ab 0.48.0).
      Wird als URL-Parameter splitview_source &uuml;bergeben.
      <ul>
        <li>same: beide Bilder aus demselben Album bzw. derselben Person (Kiosk-Standard)</li>
        <li>random: das zweite Bild darf aus einem anderen Album bzw. einer anderen Person der aktuellen Auswahl stammen
          (nur bei virtuellen Alben mit mehreren Alben oder Personen relevant)</li>
      </ul>
      Nicht gesetzt: kein URL-Parameter (es gilt die Kiosk-Konfiguration). Hat keinen Einfluss auf die Slide-Berechnung.</li>
    <li><a id="ImmichKiosk-attr-showProgressBar"></a><code>showProgressBar 0|1</code><br>
      Fortschrittsbalken mit der verbleibenden Anzeigedauer des aktuellen Bildes. Wird als URL-Parameter show_progress_bar &uuml;bergeben.
      Nicht gesetzt: kein URL-Parameter (es gilt die Kiosk-Konfiguration, Kiosk-Standard: aus).<br>
      Die Farbe ist keine Kiosk-Option; sie l&auml;sst sich im Custom-CSS des Kiosk &auml;ndern, z.B.
      <code>.progress--bar { background-color: #e5006d !important; }</code></li>
    <li><a id="ImmichKiosk-attr-progressBarPosition"></a><code>progressBarPosition top|bottom</code><br>
      Position des Fortschrittsbalkens. Wird als URL-Parameter progress_bar_position &uuml;bergeben.
      Nicht gesetzt: kein URL-Parameter (es gilt die Kiosk-Konfiguration, Kiosk-Standard: top).</li>
    <li><a id="ImmichKiosk-attr-transition"></a><code>transition none|fade|cross-fade|slide-*|push-*</code><br>
      &Uuml;bergang zwischen den Bildern: none, fade, cross-fade, slide-up|right|down|left|random, push-up|right|down|left|random.
      Wird als URL-Parameter transition &uuml;bergeben. Nicht gesetzt: kein URL-Parameter (es gilt die Kiosk-Konfiguration,
      Kiosk-Standard: none). Die Dauer eines &Uuml;bergangs l&auml;sst sich per urlParams setzen, z.B. <code>fade_transition_duration=2</code>.</li>
    <li><a id="ImmichKiosk-attr-rotationExclude"></a><code>rotationExclude &lt;Album&gt; ...</code><br>
      Alben, die die Rotation &uuml;berspringt.<br>
      Trennzeichen: Komma oder Leerzeichen.</li>
    <li><a id="ImmichKiosk-attr-rotationMax"></a><code>rotationMax &lt;Sekunden&gt;</code><br>
      Maximale Anzeigedauer pro Album. 0 oder nicht gesetzt: unbegrenzt.</li>
    <li><a id="ImmichKiosk-attr-rotationRetry"></a><code>rotationRetry &lt;Sekunden&gt;</code><br>
      Wiederholungsintervall, wenn Immich nicht antwortet. Standard: 300.</li>
    <li><a id="ImmichKiosk-attr-progressInterval"></a><code>progressInterval &lt;Sekunden&gt;</code><br>
      Aktualisierungsintervall von rotationProgress. 0 = aus. Standard: 300.</li>
    <li><a id="ImmichKiosk-attr-albumOrder"></a><code>albumOrder &lt;Album&gt; ...</code><br>
      Alben, die in dieser Reihenfolge vorn stehen; der Rest folgt alphabetisch.<br>
      Trennzeichen: Komma oder Leerzeichen.</li>
    <li><a id="ImmichKiosk-attr-albumExclude"></a><code>albumExclude &lt;Album&gt; ...</code><br>
      Alben, die komplett ausgeblendet werden.<br>
      Trennzeichen: Komma oder Leerzeichen.</li>
    <li><a id="ImmichKiosk-attr-virtualAlbums"></a><code>virtualAlbums &lt;Name&gt;=&lt;Album&gt;,&lt;Album&gt; ...</code><br>
      Fasst Alben zu einem Eintrag zusammen. Mitglieder sind Albumnamen (Pr&auml;fix-Match, z.B. Istanbul trifft
      Istanbul-2026) oder Album-IDs. Ein einzelnes Kiosk-Schl&uuml;sselwort (all, owned, shared, favorites) ist
      ebenfalls m&ouml;glich.
      Beispiel: <code>Favoriten=favorites Urlaub=T&uuml;rkei-2026,Istanbul,Barcelona</code><br>
      Personen (Namen aus <code>get people</code>, mit @ davor): <code>@a,@b</code> zeigt Bilder mit mindestens einer
      der Personen, <code>@a+@b</code> nur Bilder, auf denen alle zusammen zu sehen sind (Kiosk require_all_people).
      Personen und Alben lassen sich in einem Eintrag nicht mischen. Der Key des Moduls ben&ouml;tigt person.read,
      immich-kiosk braucht f&uuml;r seinen eigenen Key person.statistics.
      Beispiel: <code>Kinder=@Hannah,@Toni KinderZusammen=@Hannah+@Toni</code><br>
      Sternebewertung: <code>rating:1</code> bis <code>rating:5</code> zeigt alle Bilder mit genau dieser Anzahl Sterne
      (Kiosk-URL-Parameter rating), immer aktuell und ohne Immich-Album. Nicht mit Alben kombinierbar.
      Beispiel: <code>Allstars=rating:5</code><br>
      Trennzeichen: Eintr&auml;ge durch Leerzeichen, Mitglieder eines Eintrags durch Komma (Personen: Komma oder +);
      innerhalb eines Eintrags keine Leerzeichen.</li>
    <li><a id="ImmichKiosk-attr-excludePeople"></a><code>excludePeople &lt;Person&gt;,&lt;Person&gt; ...</code><br>
      Bilder mit einer dieser Personen werden nie angezeigt (Kiosk exclude_person), bei Alben wie bei Personen.
      Namen aus <code>get people</code> (optional mit @ davor, auch in Immich ausgeblendete Personen) oder Personen-IDs.
      albumImages / albumSlides ber&uuml;cksichtigen das nicht.<br>
      Trennzeichen: Komma oder Leerzeichen.</li>
    <li><a id="ImmichKiosk-attr-albumLabels"></a><code>albumLabels &lt;Album&gt;=&lt;Label&gt;,&lt;Album&gt;=&lt;Label&gt; ...</code><br>
      Eigene Labels (Readings albumLabel / albumLabelList), vor allem f&uuml;r virtuelle Alben, die sonst ihren Namen nutzen.
      &Uuml;bersteuert auch den Immich-Namen echter Alben.
      Beispiel: <code>Favoriten=&#x1FA75; Favoriten,Porsche-Museum=&#x1F3CE;&#xFE0F; Porsche Museum</code><br>
      Trennzeichen: Komma oder Zeilenumbruch; Labels d&uuml;rfen Leerzeichen enthalten, aber kein Komma.</li>
    <li><a id="ImmichKiosk-attr-albumRefreshInterval"></a><code>albumRefreshInterval &lt;Sekunden&gt;</code><br>
      Periodisches Neueinlesen der Albumliste. 0 = aus. Standard: 86400 (einmal t&auml;glich).
      Jeder Rotationsschritt liest ohnehin neu ein.</li>
    <li><a id="ImmichKiosk-attr-urlParams"></a><code>urlParams &lt;Parameter&gt;</code><br>
      Zus&auml;tzliche feste URL-Parameter, z.B. <code>image_fit=cover&amp;transition=fade</code><br>
      Trennzeichen: &amp; (wie in einer URL).</li>
    <li><a id="ImmichKiosk-attr-fullyUrl"></a><code>fullyUrl &lt;url&gt;</code><br>
      REST-Endpunkt des Fully Kiosk Browser, z.B. <code>http://10.3.3.50:2323</code>.
      Wenn gesetzt, wird die Kiosk-URL als Fully-Start-URL gespeichert und geladen, und die Befehle nextImage, prevImage,
      addToFavorites, removeFromFavorites, rating und clearRating stehen zur Verf&uuml;gung.</li>
    <li><a id="ImmichKiosk-attr-offlineAlbum"></a><code>offlineAlbum &lt;Album&gt;</code><br>
      Album (Name oder Label wie bei set album, auch ein virtuelles Album), dessen Bilder immich-kiosk f&uuml;r
      offlineMode herunterl&auml;dt. Nicht gesetzt: kein Album-Parameter, die Kiosk-Konfiguration entscheidet.
      Eine &Auml;nderung im Offline-Mode sendet die neue URL; der Kiosk-Cache beh&auml;lt die alten Bilder, bis er
      abl&auml;uft oder geleert wird (siehe offlineMode).</li>
    <li><a id="ImmichKiosk-attr-logEntryPrefix"></a><code>logEntryPrefix none|modern|&lt;Text&gt;</code><br>
      Pr&auml;fix f&uuml;r die Logeintr&auml;ge des Moduls. Standard: none.<br>
      <code>none</code>: <code>immichkiosk: loading album Favoriten</code><br>
      <code>modern</code>: <code>&#x1F5BC;&#xFE0F; immichkiosk: loading album Favoriten</code><br>
      <code>&lt;Text&gt;</code>: beliebiger Text (auch Emojis), z.B. ergibt <code>attr immichkiosk logEntryPrefix [Kiosk]</code>
      <code>[Kiosk] immichkiosk: loading album Favoriten</code></li>
  </ul><br>
  <b>FHEMApp</b>
  <ul>
    Albummen&uuml; mit Labels, das aktive Album hervorgehoben (Panel-Element des Ger&auml;ts):<br>
    <code>"menu": ["dev-albumLabelList::%s:set dev album %v"]</code><br>
    <code>"current": ["dev-albumLabel::%s:success"]</code>
  </ul><br>
  <b>Logging</b>
  <ul>
    <code>attr &lt;name&gt; verbose 4</code>: Programmablauf (set/get/attr, Anfragen mit HTTP-Status und Dauer,
    Timer, Rotationsentscheidungen, Zusammenfassung der Albumliste).<br>
    <code>attr &lt;name&gt; verbose 5</code>: zus&auml;tzlich Request- und Response-Bodies (gek&uuml;rzt auf 500 Zeichen).<br>
    API-Key und Passw&ouml;rter werden immer als *** maskiert, Logs k&ouml;nnen also unver&auml;ndert gepostet werden.
  </ul><br>
  <a id="ImmichKiosk-readings"></a>
  <b>Readings</b>
  <ul>
    <li><code>state</code> - aktuelles Album; defined / ready vor der ersten Auswahl, offline im Offline-Mode,
      disabled wenn deaktiviert</li>
    <li><code>lastError</code> - letzter Fehler mit Quelle als Pr&auml;fix (Immich: / Fully:), z.B. fehlender apiKey,
      ung&uuml;ltiger apiKey (HTTP 401), fehlende Berechtigung (HTTP 403), Verbindungsfehler, falsches fullyPassword.
      Wird nach der n&auml;chsten erfolgreichen Anfrage an dieselbe Quelle wieder gel&ouml;scht.</li>
    <li><code>album</code> - gew&auml;hltes Album; im Offline-Mode das Offline-Album bzw. offline</li>
    <li><code>albumId</code> - Immich-Album-ID(s), Kiosk-Schl&uuml;sselwort oder rating:&lt;n&gt; des gew&auml;hlten Albums</li>
    <li><code>albumImages</code> - Bildanzahl des gew&auml;hlten Albums; Favoriten / Personen / Sternebewertung: Anzahl der passenden Bilder;
      - bei den Kiosk-Schl&uuml;sselw&ouml;rtern all, owned, shared</li>
    <li><code>albumSlides</code> - Anzahl Slides des gew&auml;hlten Albums gem&auml;&szlig; Attribut layout</li>
    <li><code>albumDuration</code> - Dauer (HH:MM), bis alle Slides des gew&auml;hlten Albums einmal gezeigt wurden:
      albumSlides &times; (imageDuration + imageBuffer); unabh&auml;ngig von der Rotation</li>
    <li><code>albumList</code> - alle w&auml;hlbaren Alben in Listenreihenfolge</li>
    <li><code>albumLabelList</code> - Labels aller Alben (Original-Namen aus Immich inkl. Emojis, ohne Kommas),
      gleiche Reihenfolge wie albumList; virtuelle Alben nutzen ihren Namen, sofern nicht per albumLabels gesetzt</li>
    <li><code>albumLabel</code> - Label des gew&auml;hlten Albums</li>
    <li><code>albumCount</code> - Anzahl der w&auml;hlbaren Alben</li>
    <li><code>peopleList</code> - Namen aller benannten, nicht ausgeblendeten Personen aus Immich (f&uuml;r virtualAlbums / excludePeople; ausgeblendete nur &uuml;ber get people)</li>
    <li><code>url</code> - Kiosk-URL des gew&auml;hlten Albums (im Offline-Mode: die Offline-URL), ohne Passwort</li>
    <li><code>lastReread</code> - Zeitpunkt des letzten erfolgreichen Einlesens</li>
    <li><code>lastCommand</code> - letzter an Fully gesendeter Befehl (nextImage, prevImage, addToFavorites, removeFromFavorites, rating &lt;n&gt;, clearRating)</li>
    <li><code>offlineMode</code> - on | off</li>
    <li><code>rotation</code> - on | off</li>
    <li><code>rotationAlbum</code> - von der Rotation aktuell gezeigtes Album</li>
    <li><code>rotationUntil</code> - Uhrzeit (HH:MM) des n&auml;chsten Albumwechsels, - wenn aus</li>
    <li><code>rotationDuration</code> - tats&auml;chliche Anzeigedauer des Rotationsalbums (HH:MM): albumDuration,
      begrenzt durch rotationMax; - wenn aus</li>
    <li><code>rotationProgress</code> - Fortschritt des Rotationsalbums in Prozent (0-100)</li>
    <li>versteckt: <code>.albumData</code> - JSON mit allen Alben inkl. Original-Immich-Namen (label),
      z.B. f&uuml;r Men&uuml;s; <code>.rotationLast</code>, <code>.rotationStartTs</code>,
      <code>.rotationUntilTs</code> - interner Rotationszustand f&uuml;r die Fortsetzung nach Neustart;
      <code>.offlineRotation</code> - Rotation lief vor dem Offline-Mode;
      <code>.offlineReturn</code> - Album vor dem Offline-Mode</li>
  </ul>
</ul>

=end html_DE
=cut
