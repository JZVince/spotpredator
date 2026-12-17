#!/usr/bin/perl
use strict;
use warnings;
use POSIX qw(floor);
use Net::SMTP;

# SpotPredator Daily Report
# Reads field_messages.log from display station and generates a summary report
# Run daily at 9:16 PM via cron: 16 21 * * * perl /home/pi/spotpredator/scripts/daily_report.pl

my $log_file  = "/home/pi/spotpredator/data/logs/field_messages.log";
my $env_file  = "/home/pi/spotpredator/display_station/.env";
my $today     = get_today();

# "Report already sent today" marker — written on a successful send, holding the date. Lets the
# EVENT trigger (SUMMARY_END from the field) and the CRON FALLBACK coexist without double-sending.
my $sent_marker = "/home/pi/spotpredator/data/logs/.report_sent_date";

# --fallback: run from the late cron. It should ONLY send if today's report has NOT already gone out
# via the event trigger (SUMMARY_END). If it already sent today, exit quietly. This covers a dropped
# SUMMARY_END LoRa packet — the report still goes out (with whatever data was logged), while a normal
# night where the event fired sends exactly one email.
my $is_fallback = (grep { $_ eq '--fallback' } @ARGV) ? 1 : 0;
if ($is_fallback && -e $sent_marker) {
    if (open(my $mf, '<', $sent_marker)) {
        my $d = <$mf>;
        close($mf);
        chomp($d) if defined $d;
        if (defined $d && $d eq $today) {
            print "Fallback: today's report ($today) already sent via event trigger — skipping.\n";
            exit 0;
        }
    }
}

# Load email credentials from .env
my ($email_address, $email_password) = load_env($env_file);

# Data structures
my @heartbeats;
my @predator_alerts;
my %summary;          # SUMMARY1, SUMMARY2, SUMMARY3
my %hourly_predator;  # hour -> predator confidence from SUMMARY3

# Parse log file
open(my $fh, '<', $log_file) or die "Cannot open $log_file: $!";
while (my $line = <$fh>) {
    chomp $line;
    next unless $line =~ /^$today/;  # Only today's entries

    if ($line =~ /HEARTBEAT \| (.+) \| (\d{2}:\d{2})/) {
        push @heartbeats, { status => $1, time => $2 };
    }
    # PREDATOR line. As of 2026-09 the field device inserts a "pos=<loc>" field between the type
    # and confidence (e.g. "PREDATOR | coyote | pos=R2R | confidence=0.86 | 20:13 | ..."). The
    # "(?:pos=(\S+) \| )?" makes that position field OPTIONAL so this matches BOTH the new format
    # (capturing the location) and older logs without it — the missing pos= was why the daily
    # report's predator section came up empty after the location feature was added.
    elsif ($line =~ /PREDATOR \| (\w+) \| (?:pos=(\S+) \| )?confidence=([\d.]+) \| (\S+)/) {
        push @predator_alerts, { type => $1, position => ($2 // ''), confidence => $3, time => $4 };
    }
    elsif ($line =~ /(SUMMARY[1234]) \| (.+)/) {
        # Append SUMMARY3/4 chunks, overwrite SUMMARY1/2
        if (($1 eq 'SUMMARY3' || $1 eq 'SUMMARY4') && exists $summary{$1}) {
            $summary{$1} .= ' ' . $2;
        } else {
            $summary{$1} = $2;
        }
    }
}
close($fh);

# Parse SUMMARY3 hourly data: "6h:3 7h:1 8h:5..."
if (exists $summary{SUMMARY3}) {
    while ($summary{SUMMARY3} =~ /(\d+)h:(\d+)/g) {
        $hourly_predator{$1} = $2;
    }
}

# Second-look check results (SUMMARY4): "Checked:5 Confirmed:1 Rejected:4 08:24/raptor/96/0 18:15/fox/88/72/raptor ..."
my %verify;           # checked / confirmed / rejected counts
my @verify_rejected;  # { time, type, first, second, seen_as }
if (exists $summary{SUMMARY4}) {
    $verify{$1} = $2 while $summary{SUMMARY4} =~ /(Checked|Confirmed|Rejected|Watch):(\d+)/g;
    while ($summary{SUMMARY4} =~ m{(\d\d:\d\d)/(\w+)/(\d+)/(\d+)(?:/(\w+))?}g) {
        push @verify_rejected, { time => $1, type => $2, first => $3, second => $4, seen_as => ($5 // '') };
    }
}

# Build plain text report (saved to file)
my $report = "";
$report .= "=" x 60 . "\n";
$report .= "SpotPredator Daily Report - $today\n";
$report .= "Generated at: " . get_time() . "\n";
$report .= "=" x 60 . "\n\n";

# Predator alerts
$report .= "PREDATOR ALERTS\n";
$report .= "-" x 40 . "\n";
if (@predator_alerts) {
    $report .= scalar(@predator_alerts) . " alert(s) detected today!\n";
    for my $alert (@predator_alerts) {
        my $conf_pct = int($alert->{confidence} * 100);
        my $loc = $alert->{position} ? "  Location: $alert->{position}" : "";
        $report .= "  $alert->{time} - $alert->{type} ($conf_pct%)$loc\n";
    }
    # Location key so the codes are actionable in the email.
    $report .= "\n  Location key: turret position (C=center, L1/L2=left, R1/R2=right)\n";
    $report .= "                + frame third (L=left, M=middle, R=right).\n";
    $report .= "                e.g. R2L = right-2 position, left side of view.\n";
} else {
    $report .= "No predator alerts today.\n";
}
$report .= "\n";

# Heartbeats
$report .= "HEARTBEATS\n";
$report .= "-" x 40 . "\n";
if (@heartbeats) {
    $report .= "Received: " . scalar(@heartbeats) . "\n";
    $report .= "First:    $heartbeats[0]{time} - $heartbeats[0]{status}\n";
    $report .= "Last:     $heartbeats[-1]{time} - $heartbeats[-1]{status}\n";
} else {
    $report .= "No heartbeats received today.\n";
}
$report .= "\n";

# Field scan summary
$report .= "FIELD SCAN SUMMARY (via LoRa)\n";
$report .= "-" x 40 . "\n";
if (%summary) {
    $report .= "$summary{SUMMARY1}\n" if exists $summary{SUMMARY1};
    $report .= "$summary{SUMMARY2}\n" if exists $summary{SUMMARY2};
} else {
    $report .= "No scan summary received today.\n";
}
$report .= "\n";

# Second-look check
$report .= "SECOND-LOOK CHECK\n";
$report .= "-" x 40 . "\n";
if (%verify) {
    $report .= "Checked: $verify{Checked}   Confirmed (alerted): $verify{Confirmed}   Rejected: $verify{Rejected}\n";
    $report .= "Alerted by follow-up sighting (rejected, then seen again elsewhere): $verify{Watch}\n" if $verify{Watch};
    for my $v (@verify_rejected) {
        my $seen = $v->{seen_as} ? " (seen as $v->{seen_as})" : "";
        my $second = $v->{second} > 0 ? "$v->{second}%$seen" : "nothing found";
        $report .= "  REJECTED $v->{time} - $v->{type} first $v->{first}%, second look $second\n";
    }
    $report .= "  Note: rejected first-scan hits are still counted in Detections by Hour.\n" if $verify{Rejected};
} else {
    $report .= "No second-look data received today.\n";
}
$report .= "\n" . "=" x 60 . "\n";

# Print to stdout
print $report;

# Save plain text to file
my $report_file = "/home/pi/spotpredator/data/logs/daily_report.txt";
open(my $out, '>', $report_file) or die "Cannot write report: $!";
print $out $report;
close($out);
print "Report saved to: $report_file\n";

# Build HTML email
my $html = build_html($today);

# Send email — retry every 10 min for up to 1 hour (7 attempts: 0,10,20,30,40,50,60 min after start).
# The station's WiFi is intermittent; a single failed SMTP connect used to lose the whole day's
# report. Widened 2026-09-18 from 3×/5min to 7×/10min-over-1hr so a brief WiFi blip at report time
# is caught once the connection recovers (e.g. the station's own reconnect runs). Stops as soon as
# one send succeeds, so a healthy night still sends exactly one email.
if ($email_address && $email_password) {
    my $max_attempts = 7;
    my $retry_gap    = 600;  # seconds between attempts (10 min)
    my $sent = 0;
    for my $attempt (1 .. $max_attempts) {
        print "Email attempt $attempt/$max_attempts...\n";
        if (send_email($email_address, $email_password, $today, $html)) {
            $sent = 1;
            last;
        }
        if ($attempt < $max_attempts) {
            print "Send failed — retrying in ", int($retry_gap/60), " min...\n";
            sleep $retry_gap;
        }
    }
    # Flag file the display_station service watches: create it on total failure so the OLED can
    # show "Email Report Failure"; remove it on success so a recovered night clears the warning.
    my $flag = "/home/pi/spotpredator/data/logs/.email_report_failed";
    if ($sent) {
        print "Report emailed.\n";
        unlink $flag if -e $flag;
        # Record that today's report went out, so the cron fallback (--fallback) won't double-send.
        if (open(my $sf, '>', $sent_marker)) { print $sf $today; close($sf); }
    } else {
        print "All $max_attempts email attempts failed — report NOT sent.\n";
        if (open(my $fh, '>', $flag)) { print $fh $today; close($fh); }
    }
} else {
    print "Email not configured - skipping\n";
}

# Build HTML email body
sub build_html {
    my ($date) = @_;
    my $time = get_time();
    my $alerts_count = scalar(@predator_alerts);
    my $hb_count = scalar(@heartbeats);

    # Alert color
    my $header_color = $alerts_count > 0 ? '#c0392b' : '#2c7a2c';
    my $status_text  = $alerts_count > 0 ? "$alerts_count PREDATOR ALERT(S) TODAY" : "All Clear - No Predators Detected";

    # Predator alerts rows
    my $alert_rows = '';
    if (@predator_alerts) {
        for my $a (@predator_alerts) {
            my $conf_pct = int($a->{confidence} * 100);
            my $loc = $a->{position} // '';
            $alert_rows .= "<tr><td>$a->{time}</td><td>$a->{type}</td><td>${conf_pct}%</td><td>$loc</td></tr>\n";
        }
    } else {
        $alert_rows = '<tr><td colspan="4" style="color:#666;">No predator alerts today.</td></tr>';
    }

    # Heartbeat section
    my $hb_html = '';
    if (@heartbeats) {
        $hb_html = "<p><strong>Received:</strong> $hb_count</p>
        <p><strong>First:</strong> $heartbeats[0]{time} &mdash; $heartbeats[0]{status}</p>
        <p><strong>Last:</strong> $heartbeats[-1]{time} &mdash; $heartbeats[-1]{status}</p>";
    } else {
        $hb_html = '<p style="color:#666;">No heartbeats received today.</p>';
    }

    # Scan summary
    my $summary_html = '';
    if (%summary) {
        $summary_html .= "<p>$summary{SUMMARY1}</p>" if exists $summary{SUMMARY1};
        $summary_html .= "<p>$summary{SUMMARY2}</p>" if exists $summary{SUMMARY2};
    } else {
        $summary_html = '<p style="color:#666;">No scan summary received today.</p>';
    }

    # Second-look check section
    my $verify_html = '';
    if (%verify) {
        $verify_html = "<p><strong>Checked:</strong> $verify{Checked} &nbsp; <strong>Confirmed (alerted):</strong> $verify{Confirmed} &nbsp; <strong>Rejected:</strong> $verify{Rejected}</p>";
        $verify_html .= "<p><strong>Alerted by follow-up sighting:</strong> $verify{Watch} <span style='color:#666;'>(rejected, then seen again elsewhere within 3 min)</span></p>" if $verify{Watch};
        if (@verify_rejected) {
            $verify_html .= '<table style="width:100%;border-collapse:collapse;"><tr style="background:#f5f5f5;">'
                . '<th style="text-align:left;padding:6px;">Time</th><th style="text-align:left;padding:6px;">First scan</th>'
                . '<th style="text-align:left;padding:6px;">Second look</th></tr>';
            for my $v (@verify_rejected) {
                my $seen = $v->{seen_as} ? " (as $v->{seen_as})" : "";
                my $second = $v->{second} > 0 ? "$v->{second}%$seen" : "nothing found";
                $verify_html .= "<tr><td style='padding:6px;'>$v->{time}</td><td style='padding:6px;'>$v->{type} $v->{first}%</td><td style='padding:6px;'>$second</td></tr>";
            }
            $verify_html .= '</table><p style="color:#666;font-size:13px;">Rejected first-scan hits are still counted in Detections by Hour below.</p>';
        }
    } else {
        $verify_html = '<p style="color:#666;">No second-look data received today.</p>';
    }

    # HTML bar chart
    my $chart_html = '';
    if (%hourly_predator) {
        my @hours = sort { $a <=> $b } keys %hourly_predator;
        $chart_html .= '<table style="border-collapse:collapse;width:100%;max-width:600px;">';
        $chart_html .= '<tr><th style="text-align:left;padding:4px;">Hour</th><th style="text-align:left;padding:4px;">Detections</th><th style="padding:4px;">#</th></tr>';
        for my $h (@hours) {
            my $val = $hourly_predator{$h};
            my $bar_color = $val >= 5 ? '#c0392b' : $val >= 2 ? '#e67e22' : '#2c7a2c';
            my $bar_width = $val * 30;  # scale: 10 detections = 300px
            $chart_html .= "<tr>
                <td style='padding:4px;white-space:nowrap;'>${h}:00</td>
                <td style='padding:4px;width:100%;'>
                    <div style='background:$bar_color;width:${bar_width}px;height:20px;border-radius:3px;'></div>
                </td>
                <td style='padding:4px;text-align:right;'>${val}</td>
            </tr>\n";
        }
        $chart_html .= '</table>';
    } else {
        $chart_html = '<p style="color:#666;">No hourly data available.</p>';
    }

    return <<HTML;
<!DOCTYPE html>
<html>
<head><meta charset="UTF-8"></head>
<body style="font-family:Arial,sans-serif;max-width:650px;margin:0 auto;padding:20px;color:#333;">

  <div style="background:$header_color;color:white;padding:16px 20px;border-radius:6px;margin-bottom:20px;">
    <h2 style="margin:0;">SpotPredator Daily Report</h2>
    <p style="margin:4px 0 0;">$date &mdash; Generated at $time</p>
  </div>

  <div style="background:$header_color;color:white;padding:10px 20px;border-radius:6px;margin-bottom:20px;text-align:center;font-size:18px;font-weight:bold;">
    $status_text
  </div>

  <h3 style="border-bottom:2px solid #ddd;padding-bottom:6px;">Predator Alerts</h3>
  <table style="width:100%;border-collapse:collapse;">
    <tr style="background:#f5f5f5;">
      <th style="text-align:left;padding:8px;">Time</th>
      <th style="text-align:left;padding:8px;">Type</th>
      <th style="text-align:left;padding:8px;">Confidence</th>
      <th style="text-align:left;padding:8px;">Location</th>
    </tr>
    $alert_rows
  </table>

  <h3 style="border-bottom:2px solid #ddd;padding-bottom:6px;margin-top:24px;">Heartbeats</h3>
  $hb_html

  <h3 style="border-bottom:2px solid #ddd;padding-bottom:6px;margin-top:24px;">Field Scan Summary</h3>
  $summary_html

  <h3 style="border-bottom:2px solid #ddd;padding-bottom:6px;margin-top:24px;">Second-Look Check</h3>
  $verify_html

  <h3 style="border-bottom:2px solid #ddd;padding-bottom:6px;margin-top:24px;">Detections by Hour</h3>
  $chart_html

  <p style="margin-top:30px;font-size:12px;color:#999;">SpotPredator &mdash; Farm Predator Detection System</p>
</body>
</html>
HTML
}

# Send HTML email via Gmail SMTP SSL
sub send_email {
    my ($from, $password, $date, $html_body) = @_;

    my $subject = "SpotPredator Report - $date";
    my $alerts  = scalar(@predator_alerts);
    $subject   .= " - $alerts alert(s)" if $alerts > 0;

    eval {
        my $smtp = Net::SMTP->new(
            'smtp.gmail.com',
            Port    => 465,
            SSL     => 1,
            Timeout => 30,
        );
        die "Could not connect to Gmail SMTP" unless $smtp;

        $smtp->auth($from, $password) or die "Authentication failed";

        $smtp->mail($from);
        $smtp->to($from);
        $smtp->data();
        $smtp->datasend("From: $from\r\n");
        $smtp->datasend("To: $from\r\n");
        $smtp->datasend("Subject: $subject\r\n");
        $smtp->datasend("MIME-Version: 1.0\r\n");
        $smtp->datasend("Content-Type: text/html; charset=UTF-8\r\n");
        $smtp->datasend("\r\n");
        $smtp->datasend($html_body);
        $smtp->dataend();
        $smtp->quit();

        print "Email sent to $from\n";
    };
    if ($@) {
        print "Failed to send email: $@\n";
        return 0;   # signal failure so the caller can retry
    }
    return 1;       # sent successfully
}

# Load EMAIL_ADDRESS and EMAIL_PASSWORD from .env file
sub load_env {
    my ($path) = @_;
    my ($addr, $pass) = ('', '');
    open(my $ef, '<', $path) or return ($addr, $pass);
    while (my $line = <$ef>) {
        chomp $line;
        $line =~ s/^\s+|\s+$//g;
        next if $line =~ /^#/ or $line !~ /=/;
        my ($key, $val) = split(/=/, $line, 2);
        $key =~ s/^\s+|\s+$//g;
        $val =~ s/^\s+|\s+$//g;
        $addr = $val if $key eq 'EMAIL_ADDRESS';
        $pass = $val if $key eq 'EMAIL_PASSWORD';
    }
    close($ef);
    return ($addr, $pass);
}

# Helper: get today's date as YYYY-MM-DD
sub get_today {
    my @t = localtime(time);
    return sprintf("%04d-%02d-%02d", $t[5]+1900, $t[4]+1, $t[3]);
}

# Helper: get current time as HH:MM
sub get_time {
    my @t = localtime(time);
    return sprintf("%02d:%02d", $t[2], $t[1]);
}
