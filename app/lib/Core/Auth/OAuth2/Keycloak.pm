package Core::Auth::OAuth2::Keycloak;

use v5.14;
use Core::Base;

sub keycloak_config {
    my $self = shift;

    my $cfg = cfg('oauth2') || {};
    my $kc  = $cfg->{keycloak} || {};
    my $issuer = $kc->{issuer} or return undef;
    $issuer =~ s{/+$}{};

    return {
        issuer             => $issuer,
        authorize_endpoint => "$issuer/protocol/openid-connect/auth",
        token_endpoint     => "$issuer/protocol/openid-connect/token",
        jwks_uri           => "$issuer/protocol/openid-connect/certs",
        userinfo_endpoint  => "$issuer/protocol/openid-connect/userinfo",
        verify_mode        => 'id_token',
        base_scope         => 'openid',
        field_scopes       => { email => 'email', profile => 'profile' },
        auto_link          => ( ( $kc->{auto_link}   // 1 ) ? 1 : 0 ),
        no_register        => ( ( $kc->{no_register} // 1 ) ? 1 : 0 ),
    };
}

sub keycloak_normalize_claims {
    my $self = shift;
    my $raw = shift || {};

    return {
        subject => $raw->{sub},
        email => {
            address  => $raw->{email},
            verified => $raw->{email_verified} ? 1 : 0,
        },
        name       => $raw->{name} || $raw->{preferred_username},
        first_name => $raw->{given_name},
        last_name  => $raw->{family_name},
        picture    => $raw->{picture},
    };
}

1;
