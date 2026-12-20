use v5.14;

use Test::More;
use Core::User;

my $settings = {
    pay_systems => {
        enabled  => { payment_id => 'a' },
        disabled => { payment_id => 'b' },
    },
};

no warnings 'redefine';
local *Core::User::cfg = sub {
    return {
        enabled  => { allow_recurring => 1 },
        disabled => { allow_recurring => 0 },
    };
};
local *Core::User::get_settings = sub { $settings };

my $user = bless {}, 'Core::User';
ok( $user->has_autopayment, 'Recurring payment is available' );
is_deeply( $user->list_autopayments, { enabled => { payment_id => 'a' } },
    'Only recurring payment methods are returned' );
is_deeply( $settings->{pay_systems}{disabled}, { payment_id => 'b' },
    'Filtering preserves disabled payment methods in user settings' );

done_testing;
