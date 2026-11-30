package WebServerBackend::UserSession;

# Session - simple session management to support WebApplication

use strict;
use warnings;

use CGI;
use CGI::Cookie;
use Digest::MD5;
use Time::Local;
use FreezeThaw qw( freeze thaw );

use constant MAX_SESSION_ENTRIES => 3;
use constant SESSION_TIMEOUT => '+1d';
use constant SESSION_TIMEOUT_SECS => 24*3600;


=pod

=head1 NAME

Session - simple session management to support WebApplication

=head1 DESCRIPTION

TODO

=head1 METHODS

=over 4

=item * B<new> ()

Creates a new instance of the Session object. This overwritten version of the 
method will retrieve a Session if the session_id already exists.

=cut

sub create {
  my ($self, $cgi, $clear) = @_;

  # check if we are called properly
  unless (ref $self) {
    die "Not called as an object method.";
  }
  
  #
  # SESS-3: an explicit logout must destroy the session server-side, not merely
  # hand the browser a different id. Both logout paths arrive here with $clear
  # set -- WebApplication's 'logout=1' and WebPage::Logout -- and before this
  # the old row survived with its user reference intact, so anyone already
  # holding the old cookie value stayed authenticated indefinitely.
  #
  if ($clear) {
    my $old_id = $self->_presented_session_id($cgi);
    if (defined $old_id) {
      my $old = $self->_master->UserSession->init({ 'session_id' => $old_id });
      $old->delete() if $old;
    }
  }

  #
  # SESS-2: a session id presented by a client is a claim, never a credential.
  # It is looked up, but a miss is NOT adopted. Creating a row for an unknown
  # id let a caller choose their own session identifier (the fixation
  # primitive) and let any cookie-sending crawler INSERT without bound.
  #
  my $session;
  unless ($clear) {
    my $presented = $self->_presented_session_id($cgi);
    if (defined $presented) {
      $session = $self->_master->UserSession->init({ 'session_id' => $presented });
    }
  }

  #
  # SESS-4: enforce the session timeout. is_expired existed but was called from
  # nowhere, so a row stayed valid forever -- a cookie recovered from a log, a
  # shared machine or an old browser profile authenticated indefinitely.
  #
  # Expired rows are deleted on sight rather than merely ignored, so ordinary
  # traffic reaps the table incrementally.
  #
  if ($session and $session->is_expired) {
    $session->delete();
    $session = undef;
  }

  # nothing usable was presented -- mint an id of our own and persist that
  $session = $self->_create_with_new_id() unless $session;

  $self = $session;

  # create a cookie
  $self->{'_cookie'} = CGI::Cookie->new( -name    => 'WebSession',
					 -value   => $self->session_id,
					 -expires => SESSION_TIMEOUT,
					 -httponly => 1,
					 -secure   => 1,
					 -samesite => 'Lax' );

  #
  # SESS-3, second half: on an explicit logout, tell the browser to drop the
  # cookie altogether rather than handing it a fresh anonymous one. The row
  # just minted above is then orphaned immediately and reaped by the timeout
  # check, and the browser falls back to the cookieless TransientSession path
  # -- which is also the cacheable one, newly worth having now that RAST sits
  # behind Cloudflare.
  #
  # expire() has existed in this class since it was written and had no callers
  # anywhere in the tree.
  #
  $self->expire() if $clear;

  # add cgi to object
  $self->{'_cgi'} = $cgi || CGI->new();

  return $self;

}


=pod

=item * B<_presented_session_id> ()

The session id the client supplied in its WebSession cookie, or undef when
there is none or it is not in the canonical form this class issues (32 hex
characters). Rejecting malformed values here keeps junk out of both the lookup
and the session table.

Takes the request's existing CGI object where the caller has one. Instantiating
a second CGI object mid-request is a well-known way to consume STDIN out from
under a POST, and the old code did it on every request for want of passing the
one it already had.

=cut

sub _presented_session_id {
    my ($self, $cgi) = @_;

    $cgi ||= CGI->new();

    my $cookie = $cgi->cookie('WebSession');
    return undef unless defined $cookie and $cookie =~ /^[0-9a-f]{32}$/;
    return $cookie;
}


=pod

=item * B<_mint_session_id> ()

Generate a session id. Centralised so there is one place to repair the weak
construction below: it is an md5 over the proxy's address (a constant, now
that everything arrives via Cloudflare and elm) and Perl's non-cryptographic
rand. Tracked separately as SESS-8.

=cut

sub _mint_session_id {

    # get 'random' data. Read straight from %ENV rather than instantiating a
    # CGI object: this is now reached from the login path, and CGI->new on a
    # POST can consume STDIN. CGI::remote_host is exactly this expression.
    my $host = $ENV{'REMOTE_HOST'} || $ENV{'REMOTE_ADDR'} || 'localhost';
    my $rand = int(int(time)*rand(100));

    # hide it behind a md5 sum (32 char hex)
    my $md5 = Digest::MD5->new;
    $md5->add($host, $rand);

    return $md5->hexdigest;
}


=pod

=item * B<_mint_unused_session_id> ()

A freshly minted id that no row currently holds. The retry matters more than it
should while ids come from a 48-bit LCG rather than a CSPRNG (SESS-8), because
session_id carries a unique index and a collision would otherwise surface as a
hard failure in the middle of a request.

=cut

sub _mint_unused_session_id {
    my ($self) = @_;

    foreach my $attempt (1 .. 5) {
	my $id = $self->_mint_session_id();
	return $id unless $self->_master->UserSession->init({ 'session_id' => $id });
    }

    die "Could not generate an unused session id in " . __PACKAGE__ . ".";
}


=pod

=item * B<_create_with_new_id> ()

Persist a new session row under an id of our own choosing.

=cut

sub _create_with_new_id {
    my ($self) = @_;

    my $session = $self->SUPER::create({ 'session_id' => $self->_mint_unused_session_id(),
					 'timestamp'  => $self->_timestamp() });

    unless (ref $session) {
	die "Failure creating a session in " . __PACKAGE__ . ".";
    }

    return $session;
}


=pod

=item * B<cookie> ()

Return the session cookie

=cut

sub cookie {
  return $_[0]->{'_cookie'};
}


=pod

=item * B<expire> ()

Expire the session cookie.

=cut

sub expire {
  my ($self) = @_;

  # create new cookie in the past
  $self->{'_cookie'} = CGI::Cookie->new( -name    => 'WebSession',
					 -value   => '',
					 -expires => '-1d',
					 -httponly => 1,
					 -secure   => 1,
					 -samesite => 'Lax' );
  
}


=pod

=item * B<age> ()

Returns the age of the session in seconds. Age is determined by the latest 
use of it, ie. the timestamp of the last Session entry or the creation date
(which ever is more recent).

=cut

sub age {
  my ($self) = @_;

  #
  # This read gmtime() - epoch. In scalar context gmtime() is a *string*
  # ("Mon Nov 30 21:47:57 2026"), which numifies to 0, so age() returned
  # roughly -1.79e9 and is_expired was false for every session ever created:
  # a row untouched since 2020 reported as fresh. The sibling class
  # WebServerBackend::Session has always used time() here; this one did not.
  #
  my $epoch = $self->_timestamp_as_epoch($self->timestamp);

  #
  # An unparseable timestamp must not be treated as ancient -- that failure
  # mode would log out every user at once. Report such a session as fresh and
  # let it live.
  #
  return 0 unless defined $epoch;

  return time() - $epoch;
}


=pod

=item * B<is_expired> ()

Returns true if the age of the session is older than the SESSION_TIMEOUT_SECS. 

=cut

sub is_expired {
  return $_[0]->age > SESSION_TIMEOUT_SECS;
}


=pod

=item * B<init_session_id> ()

Returns the id of the current session. If a cookie already exists it tries to 
retrieve the session id from there, else it creates a unique id.

=cut

sub init_session_id {
    my ($self, $clear) = @_;

    #
    # Retained for compatibility -- create() no longer routes through this.
    # Note this can return a client-supplied id, so a caller must not persist
    # the result without first confirming a row already exists for it. See
    # _presented_session_id and SESS-2.
    #
    unless ($clear) {
	my $presented = $self->_presented_session_id();
	return $presented if defined $presented;
    }

    return $self->_mint_session_id();
}


=pod

=item * B<add_entry> ()

Adds a session entry to the current session.

=cut

sub add_entry {
  my ($self) = @_;

  # get the page parameter
  my $page = ($self->_cgi->param('page')) ? $self->_cgi->param('page') : undef;

  # get all other parameters
  my $parameters = {};
  foreach my $p ($self->_cgi->param()) {
    my @v = $self->_cgi->multi_param($p); 
    $parameters->{$p} = \@v;
  }

  # make a hash for the new values so we can update the entire line with just one statement
  my $attributes = {};

  # set the previous entry to the current entry
  $attributes->{previous_page} = $self->current_page;
  $attributes->{previous_parameters} = $self->current_parameters;

  # set the timestamp
  $attributes->{timestamp} = $self->_timestamp();


#
# We were overrunning the parameter size in the database
#
delete $parameters->{upload_check};
my $f = freeze($parameters);
#print STDERR Dumper(length($f), $parameters);
  # set the new params
  $attributes->{current_page} = $page;
  $attributes->{current_parameters} = freeze($parameters);

  $self->set_attributes($attributes);
  
  return $self;
}

=pod

=item * B<get_entry> ()

Retrieve a SessionItem from the current Session. The method accepts the following
(mutually exclusive) parameters:
$session->get_entry( -current => 1 );
$session->get_entry( -previous => 1 );
If no paramaters are given, the current entry will be returned. To retrieve all 
entries use $session->entries().

=cut

sub get_entry {
  my $self = shift;
  my %params = @_;

  if ($params{-current} or scalar(keys(%params)) == 0 ) {
    return { page => $self->current_page,
	     parameters => $self->current_parameters };
  }
  elsif ($params{-previous}) {
    return { page => $self->previous_page,
	     parameters => $self->previous_parameters }
  }
  return undef;
}

=pod

=back

=head1 INTERNAL METHODS

Internal or overwritten default perl methods. Do not use from outside!

=over 4

=item * B<_timestamp> ()

Constructs a mysql compatible timestamp from time() (GMT)

=cut

sub _timestamp {
  my $self = shift;
  my ($sec,$min,$hour,$day,$month,$year) = gmtime();
  $year += 1900;
  $month += 1;
  return $year."-".$month.'-'.$day.' '.$hour.':'.$min.':'.$sec;
}


=pod

=item * B<_timestamp_as_epoch> ()

Converts a msql timestamp back to epoch seconds

=cut

sub _timestamp_as_epoch {
  my ($self, $time) = @_;

  #
  # The match was unguarded: on a non-match $1..$6 keep whatever the last
  # successful match in the enclosing dynamic scope left behind, and that
  # garbage went straight into timegm. Return undef instead and let the
  # caller decide -- age() treats undef as "fresh".
  #
  return undef unless defined $time
      and $time =~ /^(\d+)-(\d+)-(\d+)[ T](\d+):(\d+):(\d+)$/;

  #
  # Matching the shape is not the same as being a real date. timegm croaks on
  # out-of-range components, and MySQL's zero date '0000-00-00 00:00:00'
  # matches the pattern above and resolves to month -1, day 0 -- which would
  # take down create() for whoever held that row, on every request. Trap it.
  #
  my $epoch = eval { timegm($6,$5,$4,$3,$2-1,$1) };

  return defined $epoch ? $epoch : undef;
}


=pod

=item * B<_cgi> ()

Returns the reference to the cgi object instance of this session.

=cut

sub _cgi {
  return $_[0]->{'_cgi'};
}

=pod

=item * B<user> ()

Getter / setter method for the user attribute of the UserSession.
This will make sure any one user only has one session at a time.

=cut

sub user {
  my ($self, $user) = @_;

  # check if the user is set to a new user
  if ($user) {

    #
    # SESS-2: rotate the session id on authentication.
    #
    # This previously adopted the *old* session's id, so the identifier a user
    # ended up authenticated under could be one chosen by somebody else before
    # they ever logged in. Minting a fresh id closes that. Every other session
    # for this user is still discarded, preserving the original
    # one-session-per-user behaviour.
    #
    my $old_sessions = $self->_master->UserSession->get_objects( { user => $user } );
    foreach my $old (@$old_sessions) {
      next if $old->session_id eq $self->session_id;
      $old->delete();
    }

    my $sid = $self->_mint_unused_session_id();
    $self->session_id($sid);
    $self->{'_cookie'} = CGI::Cookie->new( -name    => 'WebSession',
					   -value   => $sid,
					   -expires => SESSION_TIMEOUT,
					   -httponly => 1,
					   -secure   => 1,
					   -samesite => 'Lax' );

    # set the user through the parent class method
    $self->SUPER::user($user);
  }

  return $self->SUPER::user;
}

1;
