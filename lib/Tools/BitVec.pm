package Tools::BitVec;
use strict;
use warnings;
use feature qw(state);
use autodie qw(open close);
use bytes;

use Scalar::Util qw(refaddr);
use List::Util qw(all);
use File::Map qw(map_file);

use Carp qw(confess);

use Tools::Ref;

use overload (
    '""' => \&to_string,
);
use constant INT32_S => 4;
use constant BV_HEADER_SIZE => 2 * INT32_S(); # размер заголовка в байтах
use constant BV_HEADER_SIZE_BITS => BV_HEADER_SIZE() << 3; # размер заголовка в битах
use constant {
    WITHOUT_MMAP  => 0,
    USING_MMAP    => 1,
};
use constant {
    MIN      => 0, # aka MIN_VALUE: минимальное int32-значение, отображаемое на bv (ему соответствует бит 0)
    MAX      => 1, # aka MAX_VALUE: максимальное int32-значение, отображаемое на bv
    VAL_OFFS => 2, # VAL_OFFS = MIN_VALUE - BV_HEADER_SIZE, - оно здесь, просто чтобы не делать лишних вычислений
    BM_BYTES => 3, # сколько байт требуется для хранения битовой маски
    USE_MMAP => 4, # используем ли мы mmap-леный файл? если да, то save, например, работает по-другому
    BV       => 5, # ссылка на строку, хранящую набор бит. в первых (BV_HEADER_SIZE) 8-ми байтах до битовой маски
                   # она содержит префикс [min_value_int32, max_value_int32]
};
use constant RX_INT  => qr/^-?\d+$/;

BEGIN {
    for (['on', 1], ['off', 0]) {
        my ($method_t, $method_v)= @{$_};
        no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
        *{__PACKAGE__ . '::' . $method_t} = sub {
            my ($self, @values) = @_;
            if ($#_ == 1) {
                # более экономный вариант: не организуем цикл, в _check_value переиспользуем стек вызывающей функции
                &_check_value;
                vec(${$self->[BV]}, $values[0] - $self->[VAL_OFFS], 1) = $method_v;
            } else {
                my ($val_offs, $min_value, $max_value) = @{$self}[VAL_OFFS(), MIN(), MAX()];
                for ( @values ) {
                    _check_value_func($min_value, $max_value);
                    vec(${$self->[BV]}, $_ - $val_offs, 1) = $method_v;
                }
            }
        };

        *{__PACKAGE__ . '::_' . $method_t . '_unsafe'} = sub {
            my ($self, @values) = @_;
            if ($#_ == 1) {
                vec(${$self->[BV]}, $values[0] - $self->[VAL_OFFS], 1) = $method_v;
            } else {
                my $val_offs = $self->[VAL_OFFS];
                for ( @values ) {
                    vec(${$self->[BV]}, $_ - $val_offs, 1) = $method_v;
                }
            }
        };

        my $unsafe_get_method = sprintf '_get_%s_unsafe', $method_t;
        *{__PACKAGE__ . '::' . $unsafe_get_method} = sub {
            my $self = shift;
            if ($#_ == 0) {
                # экономим на спичках, не создавая здесь цикл (который в любом случае создаст map {})
                return vec(${$self->[BV]}, $_[0] - $self->[VAL_OFFS], 1) == $method_v ? ($_[0]) : ();
            } else {
                my $val_offs = $self->[VAL_OFFS];
                return map {
                    vec(${$self->[BV]}, $_ - $val_offs, 1) == $method_v ? $_ : ()
                }  @_;
            }
        };
    }

}

sub new {
    my ($class_or_self, $min_value, $max_value, $init_state) = @_;

    unless ( _check_int_range($min_value, $max_value) ) {
        confess "min must be less than max and both must be integers (negative integers is also acceptable)";
    }

    my ($bv_ptr, $bm_n_bytes) = _gen_bv($min_value, $max_value);
    my $self =
        bless  [$min_value, $max_value, $min_value - BV_HEADER_SIZE_BITS(), $bm_n_bytes, WITHOUT_MMAP(), $bv_ptr],
                ref($class_or_self) || $class_or_self;

    $self->_init($init_state) if defined $init_state;

    return $self;
}

sub _init {
    my ($self, $init_state) = @_;

    if (
        ref($init_state) eq 'GLOB'
            or
        not ref($init_state) and substr($init_state, 0, 1) eq '@'
    ) {
        my $fh_filter =
            ref($init_state) eq 'GLOB'
                ? $init_state
                : do {
                    open my $fh, '<', substr($init_state, 1) ## no critic (InputOutput::RequireBriefOpen)
                        or confess 'failed to open initial state file', substr($init_state, 1), ' for read: ', $!;
                    $fh;
                };
        # читаем построчно, потому что размер init_state-файла может быть огромным, и тогда чтение его целиком в память
        # может быть проблематичным. чтение в цикле хоть и медленное (для фильтра это не критично), но надёжное и универсальное
        while (my $value = <$fh_filter>) {
            chomp $value;
            $self->on($value);
        }
        close $fh_filter;
    } elsif (Tools::Ref::is_like_an_array($init_state)) {
        $self->on(@{$init_state});
    } else {
        confess 'invalid init_state option value. it must be array or file_handler or "@/file/path" string, but <<', $init_state, '>> given';
    }

    return;
}

sub min {
    my ($self) = @_;
    return $self->[MIN];
}

sub max {
    my ($self) = @_;
    return $self->[MAX];
}

sub get {
    my ($self, @values) = @_;
    if ($#_ == 1) {
        &_check_value;
        return vec(${$self->[BV]}, $values[0] - $self->[VAL_OFFS], 1);
    } else {
        my ($val_offs, $min_value, $max_value) = @{$self}[VAL_OFFS(), MIN(), MAX()];
        return map {
            _check_value_func($min_value, $max_value);
            vec(${$self->[BV]}, $_ - $val_offs, 1)
        }  @values;
    }
}

sub _get_unsafe {
    my ($self, @values) = @_;

    # для больших bv лучше так не делать никогда, ну или здесь нужно будет использовать итераторы
    @values = ($self->[MIN]..$self->[MAX]) unless @values;
    if ($#_ == 1) {
        return vec(${$self->[BV]}, $values[0] - $self->[VAL_OFFS], 1);
    } else {
        my $val_offs = $self->[VAL_OFFS];
        return map {
            vec(${$self->[BV]}, $_ - $val_offs, 1)
        }  @values;
    }
}

sub get_off_and_set_w_cache { ## no critic (Subroutines::RequireArgUnpacking)
    my $self = shift;
    my @values = @_;

    state $local_cache = {};
    state $dirty_cache = {};

    my $cache_key = refaddr($self);
    my $local_bv = $local_cache->{$cache_key} //= substr(${$self->[BV]}, BV_HEADER_SIZE());
    my $dirty_count = $dirty_cache->{$cache_key} //= 0;

    my $min = $self->[MIN];
    my @result;
    for my $val (@values) {
        my $bit_pos = $val - $min;
        next if vec($local_bv, $bit_pos, 1);
        vec($local_bv, $bit_pos, 1) = 1;
        push @result, $val;
    }
    my $cnt_results = scalar @result;
    $dirty_count += $cnt_results;

    # синхронизируем либо случайно, либо при большом количестве изменений
    if ($cnt_results > 0 && ($dirty_count >= 50 || rand() < 0.3)) { #} (rand() < 0.1 || $cnt_results >= int(0.15 * scalar(@values)) || $dirty_count >= 1000)) {
        substr(${$self->[BV]}, BV_HEADER_SIZE()) = $local_bv;
        $dirty_count = 0;  # сбрасываем счётчик
    }

    $dirty_cache->{$cache_key} = $dirty_count;
    return @result;
}

sub get_off_and_set { ## no critic (Subroutines::RequireArgUnpacking)
    my $self = shift;
    my ($offs, $min, $max) = @{$self}[VAL_OFFS(), MIN(), MAX()];
    my $pbv = $self->[BV];
    return map {
        if (vec(${$pbv}, $_ - $offs, 1)  == 0) {
            _check_value_func($min, $max);
            vec(${$pbv}, $_ - $offs, 1) = 1;
            ($_)
        } else {
            ()
        }
    } @_;
}

sub load { ## no critic (CognitiveComplexity::ProhibitExcessCognitiveComplexity)
    my ($class_or_self, $file_name, $use_mmap) = @_;
    my $bv;
    if ($use_mmap) {
        map_file($bv, $file_name, '+<');
    } else {
        # код чтения не уносим в функцию, чтобы избежать копирования результата возврата из функции
        open my $fh, '<:raw', $file_name;
        $bv = do { local $/; <$fh> };
        close $fh;
        chomp $bv;
    }
    if (length($bv) <= BV_HEADER_SIZE()) {
        confess "file ${file_name} seems broken: its length is insufficient to store bit vector";
    }
    my ($min_value, $max_value) = unpack('LL', substr($bv, 0, BV_HEADER_SIZE()));
    _check_int_range($min_value, $max_value)
        or confess sprintf 'invalid range specified in the file %s: [%d, %d]', $file_name, $min_value, $max_value;
    my $bm_length = _n_bytes($min_value, $max_value);
    (length($bv) - BV_HEADER_SIZE()) == $bm_length
        or confess sprintf 'stored %d bytes, but [%d, %d] range suitable only for %d bytes',
                length($bv) - BV_HEADER_SIZE(), $min_value, $max_value, $bm_length;

    my $self;
    my @construct_params = (
        $min_value, $max_value, $min_value - BV_HEADER_SIZE_BITS(),
        $bm_length,
        $use_mmap ? USING_MMAP() : WITHOUT_MMAP(),
        \$bv
    );

    if (ref $class_or_self) {
        # какой-то тупняк. здесь определённо нужен вызов умного деструктора, учитывающего все возможные типы $bv-шек
        undef ${$class_or_self->[BV]} if ref $class_or_self->[BV];
        @{$class_or_self} = @construct_params;
        $self = $class_or_self;
    } else {
        $self = bless \@construct_params, $class_or_self;
    }

    return $self;
}

sub save {
    my ($self, $maybe_file_name) = @_;
    if ($self->[USE_MMAP]) {
        File::Map::sync(${$self->[BV]})
    } else {
        open my $fh, '>:raw', $maybe_file_name;
        print $fh ${$self->[BV]};
        close $fh;
    }

    return;
}

sub _n_bytes {
    my ($min_value, $max_value) = @_;
    my $n_bits = $max_value - $min_value + 1;
    return ($n_bits >> 3) + !!($n_bits & 7);
}

sub _check_value {
    my ($self, $value) = @_;
    defined($value) and $value =~ RX_INT()
        or confess sprintf 'bitvector[%d]: passed value must be numeric, got <<%s>> instead', refaddr($self), $value;

    $value >= $self->[MIN] and $value <= $self->[MAX]
        or confess sprintf "bitvector[%d]: passed value must be between %d and %d, got %d instead", refaddr($self), @{$self}[MIN(), MAX()], $value;

    return;
}

sub _check_value_func {
    my ($min, $max) = @_;
    $_ =~ RX_INT()
        or confess sprintf 'passed value must be numeric, got <<%s>> instead', $_;

    $_ >= $min and $_ <= $max
        or confess sprintf "passed value must be between %d and %d, got %d instead", $min, $max, $_;

    return;
}

sub _check_int_range {
    my ($min_value, $max_value) = @_;
    return (
        all { defined } $min_value, $max_value
            and $min_value =~ RX_INT()
            and $max_value =~ RX_INT()
            and $min_value < $max_value
    )
}

sub to_string {
    my ($self) = @_;
    return unpack(q[B*], substr(${$self->[BV]}, BV_HEADER_SIZE()));
}

sub slow_dump {
    my ($self) = @_;
    return join ''=> $self->_get_unsafe
}

sub _gen_bv {
    my ($min, $max) = @_;
    my $bm_n_bytes = &_n_bytes;
    my $bv = pack('LL', $min, $max) . ("\0" x $bm_n_bytes);
    return (\$bv, $bm_n_bytes);
}

sub DESTROY {
    my ($self) = @_;
    if ($self->[USE_MMAP]) {
        # Вызвать unmap явно для гарантии
        File::Map::unmap(${$self->[BV]}) if defined ${$self->[BV]};
    }
    undef ${$self->[BV]};
    return;
}

1;
