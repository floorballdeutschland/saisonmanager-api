class UsersController < ApplicationController
  skip_before_action :authenticate_user, only: %i[reset_password_token]

  def reset_password_token
    # Leere Tokens, abgelaufene Links und archivierte Konten weist
    # User.find_by_password_reset_token ab.
    user = User.find_by_password_reset_token(params[:reset_token])

    unless user
      return render json: { success: false, message: 'Ungültiger oder abgelaufener Link.' }, status: :not_found
    end

    # Dieselben Regeln wie beim Ändern unter „Mein Konto" (PasswordPolicy);
    # has_secure_password prüft nur Anwesenheit und Bestätigung, nicht die Güte.
    policy_error = PasswordPolicy.error_for(params.dig(:user, :password))
    if policy_error
      return render json: { success: false, message: policy_error }, status: :unprocessable_entity
    end

    user.assign_attributes(reset_password_params)
    user.clear_password_reset_token
    if user.save
      # Die Sperrmeldung beim Login verweist auf „Passwort vergessen“; ohne das
      # Loeschen kaeme man mit dem neuen Passwort bis zum Ende des Fensters
      # trotzdem nicht hinein. Geloescht werden der Namenstopf und der Topf des
      # Netzes, von dem aus der Link eingeloest wird (siehe
      # LoginFailureCounter.reset).
      LoginFailureCounter.reset(user.user_name, ip: request.ip)
      render json: { success: true }
    else
      render json: user.errors, status: :unprocessable_entity
    end
  end

  def reset_password_params
    params.require(:user).permit(:password, :password_confirmation)
  end
end
