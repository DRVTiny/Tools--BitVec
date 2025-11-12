package Tools::Ref;
use strict;
use warnings;
use overload;

use Scalar::Util qw(blessed);

sub is_not_empty {
    my ($value) = @_;
    return (
        defined($value)
        and
        (
            not ref($value)
            or
            ref($value) eq 'HASH'
              ? scalar %{$value}
              : ref($value) eq 'ARRAY' || blessed($value) && $value->isa('MR::Collection')
                ? scalar @{$value}
                : "${value}"
        )
    );
}

sub is_not_empty_array {
    my ($value) = @_;
    # defined - быстрая проверка, намного быстрее сравнения строк ref($value) eq $value, поэтому она стоит первой и поэтому она вообще здесь есть
    return defined($value) && (ref($value) eq 'ARRAY' || blessed($value) && $value->isa('MR::Collection')) ? scalar @{$value} : 0;
}

sub is_not_empty_hash {
    my ($value) = @_;
    return (defined($value) && ref($value) eq 'HASH') ? scalar %{$value} : 0;
}

sub is_like_an_array {
    my ($value) = @_;
    return ref($value) eq 'ARRAY' || (overload::Overloaded($value) && overload::Method($value, '@{}'))
}

1;
