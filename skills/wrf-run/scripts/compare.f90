! Compare two NetCDF files written by WPS (met_em) or WRF (wrfout).
! usage: compare <fileA> <fileB> <met|wrf>
!  met: every float variable, summary of identical/different and the largest differences
!  wrf: key fields (max |A-B|, RMSE, RMSE relative to the spread of A) and the storm track
!       from the minimum surface pressure at each output time
program compare
  use netcdf
  implicit none
  character(len=512) :: fa, fb, mode
  integer :: ida, idb, nvars, v, vb, xtype, ndims, dimids(nf90_max_var_dims), d, i
  integer :: xtypeb, ndimsb, dimidsb(nf90_max_var_dims), j
  integer(kind=8) :: n
  logical :: same_shape
  character(len=nf90_max_name) :: name
  real, allocatable :: a(:), b(:)
  ! F77 API: reads a whole variable of any rank into a flat buffer
  integer, external :: nf_get_var_real
  integer :: n_same, n_diff, n_skip, n_shape
  character(len=*), parameter :: keys = 'T2 PSFC U10 V10 RAINNC Q2 T U V W QVAPOR PH TSK'
  call get_command_argument(1, fa)
  call get_command_argument(2, fb)
  call get_command_argument(3, mode)
  call chk(nf90_open(trim(fa), NF90_NOWRITE, ida))
  call chk(nf90_open(trim(fb), NF90_NOWRITE, idb))
  call chk(nf90_inquire(ida, nVariables=nvars))
  print '(a)', 'A=' // trim(fa)
  print '(a)', 'B=' // trim(fb)
  print '(a28,a14,a14,a14,a12)', 'variable', 'max|A-B|', 'RMSE', 'std(A)', 'RMSE/std'
  n_same = 0; n_diff = 0; n_skip = 0; n_shape = 0
  do v = 1, nvars
    call chk(nf90_inquire_variable(ida, v, name=name, xtype=xtype, ndims=ndims, dimids=dimids))
    if (xtype /= NF90_FLOAT) cycle
    if (nf90_inq_varid(idb, trim(name), vb) /= nf90_noerr) then
      n_skip = n_skip + 1; cycle
    end if
    ! the whole-variable reads below fill a flat buffer sized from A: B must have the same shape
    call chk(nf90_inquire_variable(idb, vb, xtype=xtypeb, ndims=ndimsb, dimids=dimidsb))
    same_shape = xtypeb == NF90_FLOAT .and. ndimsb == ndims
    n = 1
    do d = 1, ndims
      call chk(nf90_inquire_dimension(ida, dimids(d), len=i)); n = n * i
      if (same_shape) then
        call chk(nf90_inquire_dimension(idb, dimidsb(d), len=j))
        same_shape = i == j
      end if
    end do
    if (.not. same_shape .or. n > 2000000000_8) then
      n_shape = n_shape + 1; cycle
    end if
    allocate(a(n), b(n))
    call chk(nf_get_var_real(ida, v, a))
    call chk(nf_get_var_real(idb, vb, b))
    if (all(a == b)) then
      n_same = n_same + 1
    else
      n_diff = n_diff + 1
    end if
    if (trim(mode) == 'met' .or. index(' ' // keys // ' ', ' ' // trim(name) // ' ') > 0) call report(name, a, b)
    deallocate(a, b)
  end do
  print '(a,i0,a,i0,a,i0,a,i0)', 'float variables: identical=', n_same, ' different=', n_diff, ' only in A=', n_skip, &
        ' different shape (not compared)=', n_shape
  if (trim(mode) == 'wrf') call track()
contains
  subroutine report(nm, x, y)
    character(len=*), intent(in) :: nm
    real, intent(in) :: x(:), y(:)
    double precision :: rmse, sd, mean
    if (all(x == y)) return
    rmse = sqrt(sum((dble(x) - dble(y))**2) / size(x))
    mean = sum(dble(x)) / size(x)
    sd = sqrt(sum((dble(x) - mean)**2) / size(x))
    if (sd > 0d0) then
      print '(a28,es14.4,es14.4,es14.4,f12.5)', trim(nm), maxval(abs(x - y)), rmse, sd, rmse / sd
    else
      print '(a28,es14.4,es14.4,es14.4,a12)', trim(nm), maxval(abs(x - y)), rmse, sd, '-'
    end if
  end subroutine report

  subroutine track()
    integer :: nx, ny, nt, t, la(2), lb(2), dims(nf90_max_var_dims), vt
    real, allocatable :: pa(:,:,:), pb(:,:,:), ua(:,:,:), va(:,:,:), ub(:,:,:), vb(:,:,:), lm(:,:,:)
    real, allocatable :: hg(:,:,:), ta(:,:,:), tb(:,:,:)
    logical, allocatable :: sea(:,:)
    character(len=19), allocatable :: times(:)
    integer :: nd, nxb, nyb, ntb
    nxb = 0; nyb = 0; ntb = 0
    call chk(nf90_inq_varid(ida, 'PSFC', vt))
    call chk(nf90_inquire_variable(ida, vt, ndims=nd, dimids=dims))
    if (nd /= 3) then
      print '(a)', 'track: PSFC is not (x, y, time); skipped'; return
    end if
    call chk(nf90_inquire_dimension(ida, dims(1), len=nx))
    call chk(nf90_inquire_dimension(ida, dims(2), len=ny))
    call chk(nf90_inquire_dimension(ida, dims(3), len=nt))
    call chk(nf90_inq_varid(idb, 'PSFC', vt))
    call chk(nf90_inquire_variable(idb, vt, ndims=nd, dimids=dims))
    if (nd == 3) then
      call chk(nf90_inquire_dimension(idb, dims(1), len=nxb))
      call chk(nf90_inquire_dimension(idb, dims(2), len=nyb))
      call chk(nf90_inquire_dimension(idb, dims(3), len=ntb))
    end if
    ! the boundary mask below needs at least 11 points per direction
    if (nd /= 3 .or. nxb /= nx .or. nyb /= ny .or. ntb /= nt .or. nx < 11 .or. ny < 11) then
      print '(a)', 'track: A and B grids differ or are too small; skipped'; return
    end if
    allocate(pa(nx,ny,nt), pb(nx,ny,nt), ua(nx,ny,nt), va(nx,ny,nt))
    allocate(ub(nx,ny,nt), vb(nx,ny,nt), lm(nx,ny,nt), sea(nx,ny), times(nt))
    allocate(hg(nx,ny,nt), ta(nx,ny,nt), tb(nx,ny,nt))
    call get3(ida, 'PSFC', pa); call get3(idb, 'PSFC', pb)
    call get3(ida, 'U10', ua);  call get3(ida, 'V10', va)
    call get3(idb, 'U10', ub);  call get3(idb, 'V10', vb)
    call get3(ida, 'LANDMASK', lm)
    call get3(ida, 'HGT', hg); call get3(ida, 'T2', ta); call get3(idb, 'T2', tb)
    ! reduce to sea level (hypsometric, standard lapse rate) so elevated points do not win
    pa = pa * exp(9.81 * hg / (287.0 * (ta + 0.00325 * hg)))
    pb = pb * exp(9.81 * hg / (287.0 * (tb + 0.00325 * hg)))
    call chk(nf90_inq_varid(ida, 'Times', vt))
    call chk(nf90_get_var(ida, vt, times))
    ! water points away from the lateral boundary (5-point relaxation zone)
    sea = lm(:, :, 1) < 0.5
    sea(1:5, :) = .false.; sea(nx-4:nx, :) = .false.; sea(:, 1:5) = .false.; sea(:, ny-4:ny) = .false.
    print '(a)', 'storm centre = minimum sea-level pressure over interior water points; max 10 m wind over the domain'
    print '(a19,a26,a26,a10)', 'time', 'A: i  j   hPa  m/s', 'B: i  j   hPa  m/s', 'dist km'
    do t = 1, nt, 2
      la = minloc(pa(:, :, t), mask=sea); lb = minloc(pb(:, :, t), mask=sea)
      print '(a19,2i4,f8.1,f6.1,2x,2i4,f8.1,f6.1,f10.1)', times(t), &
            la(1), la(2), minval(pa(:, :, t), mask=sea) / 100., maxval(sqrt(ua(:,:,t)**2 + va(:,:,t)**2)), &
            lb(1), lb(2), minval(pb(:, :, t), mask=sea) / 100., maxval(sqrt(ub(:,:,t)**2 + vb(:,:,t)**2)), &
            27. * sqrt(real((la(1) - lb(1))**2 + (la(2) - lb(2))**2))
    end do
  end subroutine track

  subroutine get3(id, nm, x)
    integer, intent(in) :: id
    character(len=*), intent(in) :: nm
    real, intent(out) :: x(:,:,:)
    integer :: vid
    call chk(nf90_inq_varid(id, nm, vid))
    call chk(nf90_get_var(id, vid, x))
  end subroutine get3

  subroutine chk(s)
    integer, intent(in) :: s
    if (s /= nf90_noerr) then
      print *, trim(nf90_strerror(s)); call exit(1)
    end if
  end subroutine chk
end program compare
