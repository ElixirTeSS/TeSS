Paperclip::UriAdapter.register

if Rails.env.test?
  Paperclip::Attachment.default_options.merge!(
    url: "/system/_test#{ENV['TEST_ENV_NUMBER']}/:class/:attachment/:id_partition/:style/:filename")
end
