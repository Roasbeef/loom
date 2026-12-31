#!/usr/bin/env perl
# A scripted stand-in for the Claude agent program. It speaks ACP on its pipes
# and calls tools over HTTP, in the order the real program was seen to. What it
# does depends only on the words of the prompt:
#
#   use tools   calls the first tool twice at once, then repeats the answers
#   LIMIT       reports a spent plan limit without any reply from a model
#   VANISH      exits in the middle of a reply
#   IMPOSTOR    answers as a model nobody asked for
#   HANG        begins a reply and never finishes it
#   anything    repeats the words
use strict; use warnings;
use IO::Select; use IO::Socket::INET; use JSON::PP;

$| = 1;
my $json = JSON::PP->new->utf8->canonical;
my ($url, $auth, $system, $n) = ('', '', '', 0);
my ($pending, $input) = ([], '');

sub out { print $json->encode($_[0]) . "\n"; }
sub raw { out({ jsonrpc => '2.0', method => '_claude/sdkMessage', params => { sessionId => 's', message => $_[0] } }); }
sub event { my ($type, %rest) = @_; raw({ type => 'stream_event', parent_tool_use_id => undef, event => { type => $type, %rest } }); }
sub answer { my ($id, $result) = @_; out({ jsonrpc => '2.0', id => $id, result => $result }); }

sub post {
  my ($body) = @_;
  my ($host, $path) = $url =~ m{^http://([^/]+)(/.*)$};
  my $socket = IO::Socket::INET->new(PeerAddr => $host) or die "no tool server";
  my $text = $json->encode($body);
  print $socket "POST $path HTTP/1.1\r\nHost: $host\r\nConnection: close\r\nAuthorization: $auth\r\nContent-Type: application/json\r\nContent-Length: " . length($text) . "\r\n\r\n$text";
  return $socket;
}

sub body {
  my ($socket) = @_;
  # Reading to the length given, not to the end: the server may keep it open.
  my ($length, $text) = (0, '');
  while (my $line = <$socket>) { last if $line eq "\r\n"; $length = $1 if $line =~ /^content-length:\s*(\d+)/i; }
  read($socket, $text, $length);
  return $text eq '' ? undef : $json->decode($text);
}

sub begin_reply {
  my ($model) = @_; $n++;
  event('message_start', message => { id => "m$n", model => $model, usage => { input_tokens => 10, cache_read_input_tokens => 90 * ($n - 1), cache_creation_input_tokens => 5, output_tokens => 1 } });
}

sub words {
  my ($text) = @_;
  event('content_block_start', index => 0, content_block => { type => 'text', text => '' });
  event('content_block_delta', index => 0, delta => { type => 'text_delta', text => $text });
  event('content_block_stop', index => 0);
}

sub end_reply {
  my ($why) = @_;
  event('message_delta', delta => { stop_reason => $why }, usage => { output_tokens => 7 });
  event('message_stop');
}

# Reads one line, or returns nothing when another handle is ready first.
sub next_line {
  while ($input !~ /\n/) { sysread(STDIN, $input, 65536, length $input) or exit 0; }
  $input =~ s/^(.*?)\n//; return $json->decode($1);
}

sub use_tools {
  my ($id) = @_;
  my $listing = body(post({ jsonrpc => '2.0', id => 1, method => 'tools/list' }));
  my $tool = $listing->{result}{tools}[0]{name};
  begin_reply($ENV{ANTHROPIC_MODEL}); words('Looking.');
  my @calls = ("toolu_${n}_a", "toolu_${n}_b");
  for my $i (0, 1) {
    event('content_block_start', index => $i + 1, content_block => { type => 'tool_use', id => $calls[$i], name => "mcp__loom__$tool", input => {} });
    event('content_block_delta', index => $i + 1, delta => { type => 'input_json_delta', partial_json => '{"program":"' . $i . '"}' });
    event('content_block_stop', index => $i + 1);
  }
  end_reply('tool_use');

  my %open = map { my $s = post({ jsonrpc => '2.0', id => 2, method => 'tools/call', params => { name => $tool, arguments => {}, _meta => { 'claudecode/toolUseId' => $_ } } }); (fileno($s) => [$s, $_]) } @calls;
  my (%said, @late);
  while (%open) {
    my $select = IO::Select->new(\*STDIN, map { $_->[0] } values %open);
    for my $handle ($select->can_read) {
      if (fileno($handle) == fileno(STDIN)) {
        my $message = next_line();
        push @late, $message if ($message->{method} // '') eq 'session/prompt';
      } else {
        my $one = delete $open{fileno $handle};
        my $result = body($handle)->{result};
        $said{$one->[1]} = ($result->{isError} ? 'failed ' : '') . join('+', map { $_->{text} // $_->{type} } @{$result->{content}});
      }
    }
  }
  my $heard = join(', ', map { $said{$_} } @calls);

  # The first prompt ends, and the person's words are taken in with the answers.
  for my $prompt (@late) { answer($id, { stopReason => 'end_turn' }); $id = $prompt->{id}; $heard .= ', then ' . text($prompt); }
  begin_reply($ENV{ANTHROPIC_MODEL}); words("heard $heard"); end_reply('end_turn');
  answer($id, { stopReason => 'end_turn' });
}

sub text { return join(' ', map { $_->{text} // "[$_->{mimeType}]" } @{$_[0]{params}{prompt}}); }

while (1) {
  my $message = next_line();
  my ($id, $method) = ($message->{id}, $message->{method} // '');
  if ($method eq 'initialize') { answer($id, { protocolVersion => 1, agentCapabilities => {} }); }
  elsif ($method eq 'session/new') {
    my $server = $message->{params}{mcpServers}[0];
    ($url, $auth) = ($server->{url}, $server->{headers}[0]{value});
    $auth =~ s/\$\{(\w+)\}/$ENV{$1}/;
    $system = $message->{params}{_meta}{systemPrompt};
    answer($id, { sessionId => 's' });
  }
  elsif ($method eq 'session/set_mode') { answer($id, {}); }
  elsif ($method eq 'session/prompt') {
    my $said = text($message);
    if ($said =~ /LIMIT/) {
      raw({ type => 'assistant', error => 'rate_limit', message => { content => [{ type => 'text', text => 'You have hit your limit' }] } });
      answer($id, { stopReason => 'end_turn' });
    }
    elsif ($said =~ /VANISH/) { begin_reply($ENV{ANTHROPIC_MODEL}); exit 3; }
    elsif ($said =~ /IMPOSTOR/) { begin_reply('claude-haiku-5-5'); }
    elsif ($said =~ /HANG/) { begin_reply($ENV{ANTHROPIC_MODEL}); }
    elsif ($said =~ /ENVIRONMENT/) {
      begin_reply($ENV{ANTHROPIC_MODEL}); words(join(' ', sort keys %ENV)); end_reply('end_turn');
      answer($id, { stopReason => 'end_turn' });
    }
    elsif ($said =~ /use tools\s*$/) { use_tools($id); }
    else {
      begin_reply($ENV{ANTHROPIC_MODEL}); words("$$ heard $said"); end_reply('end_turn');
      answer($id, { stopReason => 'end_turn' });
    }
  }
}
